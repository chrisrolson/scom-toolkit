<#
  Turns back on exactly the notification subscriptions that Suspend-AllNotifications.ps1
  turned off, using the list it saved. Subscriptions that were already disabled before the
  suspend stay disabled.
  CHANGES SCOM. Run on a management server (OperationsManager module). Use -DryRun first.

  After a successful run, Current.csv is renamed to Restored_<time>.csv so a new suspend
  can run later. If any subscription fails to enable, Current.csv is left in place so you
  can fix the problem and run Resume again (enabling an already-enabled one is harmless).

  Examples:
    .\Resume-AllNotifications.ps1 -DryRun
    .\Resume-AllNotifications.ps1
    .\Resume-AllNotifications.ps1 -ListFile C:\Temp\SCOMDiag\NotificationSuspend\Suspended_20261210_075000.csv
#>
param(
    [string]$StateDir = 'C:\Temp\SCOMDiag\NotificationSuspend',
    [string]$ListFile,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Import-Module OperationsManager
if (-not $ListFile) { $ListFile = Join-Path $StateDir 'Current.csv' }
if (-not (Test-Path $ListFile)) {
    Write-Host "No saved list at $ListFile - nothing to resume." -ForegroundColor Red
    Write-Host "Earlier lists, if any: $(Join-Path $StateDir 'Suspended_*.csv') (use -ListFile)"
    return
}

$rows = @(Import-Csv $ListFile)
Write-Host "Saved list: $ListFile   Subscriptions to turn back on: $($rows.Count)"

if ($DryRun) {
    Write-Host 'DRY RUN - nothing changed. Would turn on:' -ForegroundColor Yellow
    $rows | Sort-Object DisplayName | ForEach-Object { Write-Host "  $($_.DisplayName)" }
    return
}

$failed = @(); $missing = @()
foreach ($r in $rows) {
    $s = Get-SCOMNotificationSubscription -Id $r.Id -ErrorAction SilentlyContinue
    if (-not $s) { $missing += $r.DisplayName; Write-Host "  NOT FOUND (deleted?): $($r.DisplayName)" -ForegroundColor Yellow; continue }
    try { $s | Enable-SCOMNotificationSubscription -ErrorAction Stop }
    catch { $failed += $r.DisplayName; Write-Host "  FAILED: $($r.DisplayName): $($_.Exception.Message)" -ForegroundColor Red }
}

$ok = $rows.Count - $failed.Count - $missing.Count
$enabledNow = @(Get-SCOMNotificationSubscription | Where-Object Enabled).Count
Write-Host ''
Write-Host ("Turned back on {0} of {1}. Enabled now: {2}." -f $ok, $rows.Count, $enabledNow) -ForegroundColor Green
if ($missing) { Write-Host "Not found: $($missing.Count) (listed above)." -ForegroundColor Yellow }

if ($failed) {
    Write-Host "$($failed.Count) failed - the saved list was left in place. Fix and run Resume again." -ForegroundColor Red
} elseif ($ListFile -eq (Join-Path $StateDir 'Current.csv')) {
    $dest = Join-Path $StateDir ('Restored_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.csv')
    Move-Item $ListFile $dest
    Write-Host "Saved list archived to $dest"
}
