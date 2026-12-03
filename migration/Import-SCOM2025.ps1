<#
.SYNOPSIS
  Import a SCOM 2022 export (from Export-SCOM2022.ps1) into SCOM 2025.
  Run on a management server in the NEW management group as a SCOM admin.

.PHASES
  1. Sealed MPs from the gap list, from original .mp/.mpb files in -SealedSource
  2. Unsealed MPs (groups, overrides, roles) with dependency-order retry passes
  3. Notifications Internal Library LAST (backs up the current 2025 one first)
  4. Re-enable agent proxy per the 2022 agent list
  5. Post-import report

.EXAMPLE
  .\Import-SCOM2025.ps1 -MS newms01.corp.contoso.com -ExportRoot C:\temp\SCOM2022_Export_20260101_1300 -SealedSource C:\temp\SealedMPs
#>
param(
  [Parameter(Mandatory)] [string]$ExportRoot,
  [string]$SealedSource,
  [Parameter(Mandatory)] [string]$MS,   # FQDN of a new management server
  [switch]$SkipNotifications
)

$ErrorActionPreference = 'Stop'
Import-Module OperationsManager
New-SCOMManagementGroupConnection -ComputerName $MS

$log = Join-Path $ExportRoot "import_$(Get-Date -Format yyyyMMdd_HHmm).log"
function Log($m) { $l = "$(Get-Date -Format s)  $m"; Write-Host $l; Add-Content $log $l }

# Import a set of MP files, retrying until no more progress (handles dependency order)
function Import-WithRetry([System.IO.FileInfo[]]$Files, [string]$Label) {
  $pending = [System.Collections.ArrayList]@($Files)
  $errors = @{}
  do {
    $progress = $false
    foreach ($f in @($pending)) {
      try {
        Import-SCOMManagementPack -Fullname $f.FullName
        Log "[$Label] Imported $($f.Name)"
        $pending.Remove($f); $progress = $true
      } catch { $errors[$f.Name] = $_.Exception.Message }
    }
  } while ($progress -and $pending.Count)
  foreach ($f in $pending) { Log "[$Label] FAILED $($f.Name): $($errors[$f.Name])" }
  return $pending.Count
}

# Unsealed MPs that must NOT be carried over
$exclude = @(
  'Microsoft.SystemCenter.OperationsManager.DefaultUser.xml',        # Default MP - overwrites 2025's
  'Microsoft.SystemCenter.SecureReferenceOverride.xml',              # Run As bindings - accounts don't exist yet
  'Microsoft.SystemCenter.GlobalServiceMonitor.SecureReferenceOverride.xml'
)
$notifFile = 'Microsoft.SystemCenter.Notifications.Internal.xml'

# ---------- Phase 1: sealed gap MPs ----------
$gapCsv = Join-Path $ExportRoot 'MPs_MissingOnNew.csv'
if ($SealedSource -and (Test-Path $gapCsv)) {
  $gap = Import-Csv $gapCsv | ? { $_.Sealed -eq 'True' } | % Name
  $files = Get-ChildItem $SealedSource -Recurse -Include *.mp, *.mpb | ? { $gap -contains $_.BaseName }
  $missing = $gap | ? { $_ -notin $files.BaseName }
  $missing | % { Log "[Sealed] No source file found for $_" }
  if ($files) { $f = Import-WithRetry $files 'Sealed'; Log "[Sealed] $f failed" }
} else { Log "[Sealed] Skipped (no -SealedSource or no gap CSV)" }

# ---------- Phase 2: unsealed MPs ----------
$unsealed = Get-ChildItem (Join-Path $ExportRoot 'MPs\Unsealed') -Filter *.xml |
  ? { $_.Name -notin $exclude -and $_.Name -ne $notifFile }
$f = Import-WithRetry $unsealed 'Unsealed'
Log "[Unsealed] $($unsealed.Count - $f) imported, $f failed"

# ---------- Phase 3: Notifications Internal Library ----------
if (-not $SkipNotifications) {
  $nf = Join-Path $ExportRoot "MPs\Unsealed\$notifFile"
  if (Test-Path $nf) {
    $bk = Join-Path $ExportRoot 'Backup_2025_Notifications'
    $null = New-Item -ItemType Directory -Force -Path $bk
    Get-SCOMManagementPack -Name 'Microsoft.SystemCenter.Notifications.Internal' | Export-SCOMManagementPack -Path $bk
    Log "[Notifications] Backed up current 2025 library to $bk"
    try { Import-SCOMManagementPack -Fullname $nf; Log "[Notifications] Imported" }
    catch { Log "[Notifications] FAILED: $($_.Exception.Message)" }
  } else { Log "[Notifications] $notifFile not found in export" }
}

# ---------- Phase 4: agent proxy ----------
$agentsCsv = Join-Path $ExportRoot 'Inventory\Agents.csv'
if (Test-Path $agentsCsv) {
  $n = 0
  foreach ($row in Import-Csv $agentsCsv | ? { $_.ProxyEnabled -eq 'True' }) {
    $a = Get-SCOMAgent -DNSHostName $row.DisplayName -ErrorAction SilentlyContinue
    if ($a -and -not $a.ProxyingEnabled.Value) { $a | Enable-SCOMAgentProxy; $n++ }
  }
  Log "[Proxy] Enabled on $n agents"
}

# ---------- Phase 5: report ----------
$rep = Join-Path $ExportRoot 'PostImport'
$null = New-Item -ItemType Directory -Force -Path $rep
Get-SCOMNotificationChannel      | Select DisplayName, Enabled, @{n='Type';e={$_.GetType().Name}}, @{n='SmtpServer';e={$_.Endpoint.PrimaryServer.Address}} | Export-Csv "$rep\Channels.csv" -NoTypeInformation
Get-SCOMNotificationSubscriber   | Select Name, @{n='Devices';e={($_.Devices | % Address) -join ';'}} | Export-Csv "$rep\Subscribers.csv" -NoTypeInformation
Get-SCOMNotificationSubscription | Select DisplayName, Enabled | Export-Csv "$rep\Subscriptions.csv" -NoTypeInformation
Get-SCOMUserRole                 | Select DisplayName, @{n='Users';e={$_.Users -join ';'}} | Export-Csv "$rep\UserRoles.csv" -NoTypeInformation
Get-SCOMGroup                    | Select DisplayName | Export-Csv "$rep\Groups.csv" -NoTypeInformation

$disabled = @(Get-SCOMNotificationSubscription | ? { -not $_.Enabled })
Log "[Report] Channels $(@(Get-SCOMNotificationChannel).Count), Subscribers $(@(Get-SCOMNotificationSubscriber).Count), Subscriptions $(@(Get-SCOMNotificationSubscription).Count) ($($disabled.Count) disabled), Groups $(@(Get-SCOMGroup).Count)"
Log "Done. Review FAILED lines above and $rep"
