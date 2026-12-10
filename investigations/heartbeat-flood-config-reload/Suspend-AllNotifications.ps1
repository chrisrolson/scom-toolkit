<#
  Turns off every enabled notification subscription, after saving the list, so nobody is
  emailed (or paged, or ticketed) during a known noisy window. Alerts are still raised and
  visible in the console; only notifications stop. Pair with Resume-AllNotifications.ps1.
  CHANGES SCOM. Run on a management server (OperationsManager module). Use -DryRun first.

  Safety:
    - The list of subscriptions it turns off is saved to <StateDir>\Current.csv before
      anything changes. Resume-AllNotifications.ps1 turns back on exactly those, so
      subscriptions that were already disabled stay disabled.
    - It refuses to run while Current.csv exists (a previous suspend not yet resumed),
      because a second run would save a shorter list and strand the first batch.
    - -Keep is a regex of display names to leave running throughout (e.g. public safety).
      Those are never touched.
    - -Only is a regex of display names to suspend; nothing else is touched. Use it to test
      the suspend/resume cycle on one subscription before doing them all.

  Examples:
    .\Suspend-AllNotifications.ps1 -DryRun
    .\Suspend-AllNotifications.ps1
    .\Suspend-AllNotifications.ps1 -Keep 'CAD|911|NCIC|Rave'
    .\Suspend-AllNotifications.ps1 -Only '^Veritas Support Event Subscription$'   # test on one

  Output (<StateDir>, default C:\Temp\SCOMDiag\NotificationSuspend\):
    Current.csv                 subscriptions turned off by this run (read by Resume)
    Suspended_<time>.csv        permanent copy of the same list
    Kept_<time>.csv             enabled subscriptions left running because of -Keep
#>
param(
    [string]$Keep,
    [string]$Only,
    [string]$StateDir = 'C:\Temp\SCOMDiag\NotificationSuspend',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Import-Module OperationsManager
New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
$current = Join-Path $StateDir 'Current.csv'
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'

if (Test-Path $current) {
    Write-Host "A previous suspend has not been resumed: $current exists." -ForegroundColor Red
    Write-Host 'Run .\Resume-AllNotifications.ps1 first (or move that file aside if you are sure).'
    return
}

$enabled = @(Get-SCOMNotificationSubscription | Where-Object Enabled)
if ($Only) {
    $enabled = @($enabled | Where-Object { $_.DisplayName -match $Only })
    if ($enabled.Count -eq 0) { Write-Host "No enabled subscription matches -Only '$Only'." -ForegroundColor Red; return }
    Write-Host "-Only '$Only' matches $($enabled.Count) enabled subscription(s); nothing else will be touched."
}
if ($Keep) {
    $kept = @($enabled | Where-Object { $_.DisplayName -match $Keep })
    $off  = @($enabled | Where-Object { $_.DisplayName -notmatch $Keep })
} else { $kept = @(); $off = $enabled }

Write-Host ("Enabled subscriptions: {0}   To turn off: {1}   Kept running: {2}" -f $enabled.Count, $off.Count, $kept.Count)
if ($kept) { Write-Host 'Kept running:'; $kept | ForEach-Object { Write-Host "  $($_.DisplayName)" } }

if ($DryRun) {
    Write-Host ''
    Write-Host 'DRY RUN - nothing changed. Would turn off:' -ForegroundColor Yellow
    $off | Sort-Object DisplayName | ForEach-Object { Write-Host "  $($_.DisplayName)" }
    return
}
if ($off.Count -eq 0) { Write-Host 'Nothing to turn off.'; return }

# Save first, then change
$off  | Select-Object DisplayName, Id | Export-Csv $current -NoTypeInformation
Copy-Item $current (Join-Path $StateDir "Suspended_$stamp.csv")
if ($kept) { $kept | Select-Object DisplayName, Id | Export-Csv (Join-Path $StateDir "Kept_$stamp.csv") -NoTypeInformation }

$failed = @()
foreach ($s in $off) {
    try { $s | Disable-SCOMNotificationSubscription -ErrorAction Stop }
    catch { $failed += $s.DisplayName; Write-Host "  FAILED: $($s.DisplayName): $($_.Exception.Message)" -ForegroundColor Red }
}

$stillOn = @(Get-SCOMNotificationSubscription | Where-Object Enabled).Count
Write-Host ''
if ($Only) {
    Write-Host ("Turned off {0} of {1}. Enabled subscriptions now: {2}." -f ($off.Count - $failed.Count), $off.Count, $stillOn) -ForegroundColor Green
    $off | ForEach-Object { $c = Get-SCOMNotificationSubscription -Id $_.Id; Write-Host ("  {0}: Enabled = {1}" -f $c.DisplayName, $c.Enabled) }
} else {
    Write-Host ("Turned off {0} of {1}. Enabled now: {2} (should equal the {3} kept)." -f ($off.Count - $failed.Count), $off.Count, $stillOn, $kept.Count) -ForegroundColor Green
}
Write-Host "Saved list: $current"
Write-Host 'To turn them back on: .\Resume-AllNotifications.ps1'
