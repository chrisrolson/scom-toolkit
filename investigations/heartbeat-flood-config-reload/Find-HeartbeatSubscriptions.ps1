<#
  Lists the enabled notification subscriptions that could send Health Service Heartbeat
  Failure (or Failed to Connect to Computer) alerts, so they can be muted for a known
  window instead of turning off every subscription.
  READ-ONLY. Run on a management server (OperationsManager module).

  A subscription is listed when either:
    - MentionsHeartbeat: its criteria name the heartbeat alert or reference the
      Health Service Heartbeat / Computer Down monitors, or
    - AllObjects: it isn't limited to any group, class or object AND its criteria don't
      narrow it to specific alerts, rules or monitors, so it matches every alert of its
      severity/priority (heartbeats included).
  Subscriptions limited to groups usually don't receive heartbeat alerts, because those
  alerts belong to Health Service Watcher objects, not to the agents' computers.

  Check the list against who actually received the flood before muting anything.

  Examples:
    .\Find-HeartbeatSubscriptions.ps1

  Output (C:\Temp\SCOMDiag\HeartbeatSubs_<time>\):
    HeartbeatSubscriptions.csv   name, why it's listed, scope counts, ID
    HeartbeatSubs.txt            one subscription ID per line (edit, then use to disable/enable)
#>
param(
    [string]$OutRoot = 'C:\Temp\SCOMDiag'
)
$ErrorActionPreference = 'Continue'
Import-Module OperationsManager -ErrorAction Stop
$out = Join-Path $OutRoot ('HeartbeatSubs_' + (Get-Date -Format 'yyyyMMdd_HHmm'))
New-Item -ItemType Directory -Path $out -Force | Out-Null

$hb = @(Get-SCOMMonitor -Name 'Microsoft.SystemCenter.HealthService.Heartbeat', 'Microsoft.SystemCenter.HealthService.ComputerDown' -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Id.Guid })
if (-not $hb) { Write-Host 'Heartbeat monitors not found by name; matching on the word "Heartbeat" only.' -ForegroundColor Yellow }

$all = @(Get-SCOMNotificationSubscription)
$cand = foreach ($s in $all | Where-Object Enabled) {
    $cfg = $s.Configuration
    $c = [string]$cfg.Criteria
    $groups  = @($cfg.MonitoringObjectGroupIds | Where-Object { $_ }).Count
    $classes = @($cfg.MonitoringClassIds | Where-Object { $_ }).Count
    $objects = @($cfg.MonitoringObjectIds | Where-Object { $_ }).Count
    $hbRef  = ($c -match 'Heartbeat') -or [bool]@($hb | Where-Object { $c -match $_ }).Count
    $narrow = $c -match 'ProblemId|MonitoringRuleId|<Property>Name</Property>'
    $allObj = ($groups + $classes + $objects) -eq 0
    if ($hbRef -or ($allObj -and -not $narrow)) {
        [pscustomobject]@{
            Subscription      = $s.DisplayName
            MentionsHeartbeat = $hbRef
            AllObjects        = $allObj
            Groups            = $groups
            Classes           = $classes
            Objects           = $objects
            Id                = $s.Id
        }
    }
}
$cand = @($cand | Sort-Object @{e={ -not $_.MentionsHeartbeat }}, Subscription)

$cand | Export-Csv (Join-Path $out 'HeartbeatSubscriptions.csv') -NoTypeInformation
$cand | ForEach-Object { $_.Id.ToString() } | Set-Content (Join-Path $out 'HeartbeatSubs.txt')

Write-Host ("Enabled subscriptions: {0}   Could send heartbeat alerts: {1}" -f @($all | Where-Object Enabled).Count, $cand.Count)
$cand | Format-Table Subscription, MentionsHeartbeat, AllObjects -AutoSize
Write-Host 'Remove any line you do not want muted from HeartbeatSubs.txt, then:'
Write-Host '  Get-Content <path>\HeartbeatSubs.txt | ForEach-Object { Get-SCOMNotificationSubscription -Id $_ | Disable-SCOMNotificationSubscription }'
Write-Host '  ...and afterwards the same with Enable-SCOMNotificationSubscription.'
Write-Host "Output: $out"
