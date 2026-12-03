<#
.SYNOPSIS
  Full export/inventory of a SCOM 2022 management group for migration to SCOM 2025.
  Run on a management server in the OLD management group (or any box with the
  OperationsManager module) as a SCOM admin. Read-only on the old MG.

.EXAMPLE
  .\Export-SCOM2022.ps1 -OldMS oldms01.corp.contoso.com -NewMS newms01.corp.contoso.com

.OUTPUT
  <OutRoot>\MPs\Unsealed       - importable unsealed MPs (groups, overrides, user roles, Notifications Internal Library)
  <OutRoot>\MPs\SealedXml      - XML of sealed MPs (REFERENCE ONLY - import sealed MPs from original .mp/.mpb files)
  <OutRoot>\Inventory\*.csv    - agents, MPs, groups + members, notifications, roles, Run As, overrides, settings
  <OutRoot>\Inventory\*.xml    - raw settings objects (Clixml)
  <OutRoot>\MPs_MissingOnNew.csv - MPs present on 2022 but missing/older on 2025 (if -NewMS given)
  <OutRoot>.zip
#>
param(
  [Parameter(Mandatory)][string]$OldMS,   # FQDN of an old management server
  [string]$NewMS,                          # optional: FQDN of a new management server, for the MP gap report
  [string]$OutRoot = "C:\temp\SCOM2022_Export_$(Get-Date -Format yyyyMMdd_HHmm)"
)

$ErrorActionPreference = 'Stop'
Import-Module OperationsManager
New-SCOMManagementGroupConnection -ComputerName $OldMS

$unsealed = Join-Path $OutRoot 'MPs\Unsealed'
$sealed   = Join-Path $OutRoot 'MPs\SealedXml'
$inv      = Join-Path $OutRoot 'Inventory'
$null = New-Item -ItemType Directory -Force -Path $unsealed, $sealed, $inv
$log = Join-Path $OutRoot 'export.log'

function Log($m) { $l = "$(Get-Date -Format s)  $m"; Write-Host $l; Add-Content $log $l }

# Projected objects -> CSV
function Save-Csv($Name, [scriptblock]$Block) {
  try { $d = @(& $Block); $d | Export-Csv (Join-Path $inv "$Name.csv") -NoTypeInformation; Log "$Name : $($d.Count)" }
  catch { Log "$Name FAILED: $_" }
}
# Small raw objects -> Clixml + readable txt
function Save-Raw($Name, [scriptblock]$Block) {
  try {
    $d = @(& $Block)
    $d | Export-Clixml (Join-Path $inv "$Name.xml") -Depth 3
    $d | Format-List * | Out-File (Join-Path $inv "$Name.txt") -Width 300
    Log "$Name : $($d.Count)"
  } catch { Log "$Name FAILED/unavailable: $_" }
}

Log "Connected to $OldMS. Output: $OutRoot"

# ---------- Management packs ----------
$mps = Get-SCOMManagementPack
Save-Csv 'ManagementPacks' { $mps | Select Name, DisplayName, Version, Sealed, KeyToken, LastModified | Sort Name }

foreach ($mp in $mps) {
  try { $mp | Export-SCOMManagementPack -Path ($(if ($mp.Sealed) { $sealed } else { $unsealed })) }
  catch { Log "MP export failed: $($mp.Name) - $_" }
}
Log "Exported $(@($mps | ? {-not $_.Sealed}).Count) unsealed, $(@($mps | ? Sealed).Count) sealed (xml)"

if ($NewMS) {
  try {
    $new = Get-SCOMManagementPack -ComputerName $NewMS
    $newIdx = @{}; $new | % { $newIdx[$_.Name] = $_.Version }
    $mps | ? { -not $newIdx.ContainsKey($_.Name) -or $newIdx[$_.Name] -lt $_.Version } |
      Select Name, DisplayName, Sealed, @{n='OldVersion';e={$_.Version}}, @{n='NewVersion';e={$newIdx[$_.Name]}} |
      Sort Sealed, Name | Export-Csv (Join-Path $OutRoot 'MPs_MissingOnNew.csv') -NoTypeInformation
    Log "MP gap report written (compared against $NewMS)"
  } catch { Log "MP compare against $NewMS FAILED: $_" }
}

# ---------- Agents / servers ----------
Save-Csv 'Agents' {
  Get-SCOMAgent | Select DisplayName, PrincipalName, Version, HealthState, ActionAccountIdentity, InstallTime,
    @{n='PrimaryMS';e={$_.PrimaryManagementServerName}},
    @{n='FailoverMS';e={($_.GetFailoverManagementServers() | % DisplayName) -join ';'}},
    @{n='ProxyEnabled';e={$_.ProxyingEnabled.Value}}
}
Save-Csv 'ManagementServers' {
  Get-SCOMManagementServer | Select DisplayName, IsGateway, HealthState, Version, ActionAccountIdentity,
    @{n='FailoverMS';e={($_.GetFailoverManagementServers() | % DisplayName) -join ';'}}
}
Save-Csv 'AgentlessComputers' { Get-SCOMAgentlessManagedComputer | Select DisplayName, @{n='Proxy';e={$_.ProxyAgentPrincipalName}} }
Save-Csv 'UnixLinuxAgents'   { Get-SCXAgent | Select Name, ManagementServer, AgentVersion, UnixDistribution }

# ---------- Groups ----------
$groups = Get-SCOMGroup
Save-Csv 'Groups' {
  $groups | Select DisplayName, FullName,
    @{n='ManagementPack';e={ try { (Get-SCOMClass -Name $_.FullName).GetManagementPack().Name } catch { '' } }}
}
Save-Csv 'GroupMembers' {
  foreach ($g in $groups) {
    try { $g.GetRelatedMonitoringObjects() | % { [pscustomobject]@{ Group = $g.DisplayName; Member = $_.DisplayName; Class = $_.FullName } } }
    catch { }
  }
}

# ---------- Notifications ----------
Save-Csv 'NotificationChannels' {
  Get-SCOMNotificationChannel | Select DisplayName, Name, Description, Enabled,
    @{n='Type';e={$_.GetType().Name}},
    @{n='SmtpServer';e={$_.Endpoint.PrimaryServer.Address}},
    @{n='SmtpPort';e={$_.Endpoint.PrimaryServer.PortNumber}},
    @{n='From';e={$_.From}},
    @{n='CommandPath';e={$_.ApplicationName}}
}
Save-Raw 'NotificationChannels_raw' { Get-SCOMNotificationChannel }

Save-Csv 'NotificationSubscribers' {
  Get-SCOMNotificationSubscriber | Select Name,
    @{n='Devices';e={($_.Devices | % { "$($_.Protocol):$($_.Address)" }) -join ';'}}
}
Save-Csv 'NotificationSubscriptions' {
  Get-SCOMNotificationSubscription | Select DisplayName, Name, Enabled,
    @{n='To';e={($_.ToRecipients | % Name) -join ';'}},
    @{n='Cc';e={($_.CcRecipients | % Name) -join ';'}},
    @{n='Channels';e={($_.Actions | % DisplayName) -join ';'}},
    @{n='GroupScopeIds';e={($_.Configuration.MonitoringObjectGroupIds) -join ';'}},
    @{n='ClassScopeIds';e={($_.Configuration.MonitoringClassIds) -join ';'}},
    @{n='Criteria';e={$_.Configuration.Criteria}}
}

# ---------- Security ----------
Save-Csv 'UserRoles' {
  Get-SCOMUserRole | Select Name, DisplayName, Description, IsSystem,
    @{n='Users';e={$_.Users -join ';'}},
    @{n='ManagementPack';e={ try { $_.GetManagementPack().Name } catch { '' } }}
}
Save-Csv 'RunAsAccounts' {
  Get-SCOMRunAsAccount | Select Name, Description, AccountType, Domain, UserName, SecureStorageId
}
Save-Csv 'RunAsProfiles' { Get-SCOMRunAsProfile | Select Name, DisplayName, Description }
Save-Csv 'RunAsDistribution' {
  foreach ($a in Get-SCOMRunAsAccount) {
    try { Get-SCOMRunAsDistribution -RunAsAccount $a | % { [pscustomobject]@{ Account = $a.Name; Security = $_.Security; Distribution = ($_.SecureDistribution | % DisplayName) -join ';' } } }
    catch { }
  }
}

# ---------- Overrides (flag instance-targeted ones: these may not survive the move) ----------
Save-Csv 'Overrides' {
  Get-SCOMOverride | Select Name, Property, Value, Enforced,
    @{n='ManagementPack';e={$_.GetManagementPack().Name}},
    @{n='Context';e={$_.Context.Identifier.Path -join '.'}},
    @{n='InstanceSpecific';e={[bool]$_.ContextInstance}},
    @{n='ContextInstance';e={$_.ContextInstance}}
}

# ---------- Global settings / config ----------
Save-Raw 'AlertResolutionStates'   { Get-SCOMAlertResolutionState }
Save-Raw 'AlertResolutionSetting'  { Get-SCOMAlertResolutionSetting }
Save-Raw 'DatabaseGrooming'        { Get-SCOMDatabaseGroomingSetting }
Save-Raw 'HeartbeatSetting'        { Get-SCOMHeartbeatSetting }
Save-Raw 'AgentApprovalSetting'    { Get-SCOMAgentApprovalSetting }
Save-Raw 'ReportingSetting'        { Get-SCOMReportingSetting }
Save-Raw 'WebAddressSetting'       { Get-SCOMWebAddressSetting }
Save-Raw 'DataWarehouseSetting'    { Get-SCOMDataWarehouseSetting }
Save-Raw 'Connectors'              { Get-SCOMConnector }
Save-Raw 'ADAgentAssignment'       { Get-SCOMADAgentAssignment }
Save-Raw 'ResourcePools'           { Get-SCOMResourcePool | Select DisplayName, Name, IsDynamic, @{n='Members';e={($_.Members | % DisplayName) -join ';'}}, @{n='Observers';e={($_.Observers | % DisplayName) -join ';'}} }
Save-Raw 'MaintenanceSchedules'    { Get-SCOMMaintenanceScheduleList }
Save-Raw 'TieredManagementGroups'  { Get-SCOMTieredManagementGroup }

# ---------- Package ----------
Compress-Archive -Path "$OutRoot\*" -DestinationPath "$OutRoot.zip" -Force
Log "Done. Zip: $OutRoot.zip"
