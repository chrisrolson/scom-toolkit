<#
  Run on a management server in the NEW management group.
  Reads C:\Temp\UserRoles_Export.csv (from Export-UserRoles.ps1 on the old MG).
    - Built-in roles: ADDS missing members (never removes existing members)
    - Custom roles: creates them with profile, members, group scope, task scope
    - Skips custom roles that already exist
  Use -DryRun first. Use -First 1 to test a single custom role live.

  Examples:
    .\Import-UserRoles.ps1 -DryRun
    .\Import-UserRoles.ps1 -First 1
    .\Import-UserRoles.ps1
#>
param(
    [string]$CsvPath = 'C:\Temp\UserRoles_Export.csv',
    [switch]$DryRun,
    [int]$First = 0
)
Import-Module OperationsManager -ErrorAction Stop

$rows = Import-Csv $CsvPath
$existing = Get-SCOMUserRole
$out = @()
$customDone = 0

foreach ($row in $rows) {
    $users = @($row.Users -split ';' | Where-Object { $_.Trim() })

    # ---- Built-in roles: add missing members only ----
    if ($row.IsSystem -eq 'True') {
        $target = $existing | Where-Object { $_.Name -eq $row.Name } | Select-Object -First 1
        if (-not $target) { $out += "$($row.DisplayName) -- SKIP: built-in role not found on new MG"; continue }
        $current = @($target.Users)
        $add = @($users | Where-Object { $current -notcontains $_ })
        if (-not $add) { $out += "$($row.DisplayName) -- OK: members already present"; continue }
        if ($DryRun) { $out += "$($row.DisplayName) -- DRYRUN: would add $($add -join ', ')"; continue }
        try {
            Set-SCOMUserRole -UserRole $target -User (@($current) + $add) -ErrorAction Stop
            $out += "$($row.DisplayName) -- ADDED MEMBERS: $($add -join ', ')"
        } catch { $out += "$($row.DisplayName) -- ERROR: $($_.Exception.Message)" }
        continue
    }

    # ---- Custom roles ----
    if ($First -gt 0 -and $customDone -ge $First) { continue }
    if ($existing | Where-Object { $_.Name -eq $row.Name -or $_.DisplayName -eq $row.DisplayName }) {
        $out += "$($row.DisplayName) -- SKIP: already exists"; continue
    }

    $p = @{ Name = $row.Name; DisplayName = $row.DisplayName; ErrorAction = 'Stop' }
    if ($row.Description) { $p.Description = $row.Description }
    if ($users) { $p.Users = $users }
    $known = $true
    switch ($row.Profile) {
        'Operator'         { $p.Operator = $true }
        'ReadOnlyOperator' { $p.ReadOnlyOperator = $true }
        'AdvancedOperator' { $p.AdvancedOperator = $true }
        'Author'           { $p.Author = $true }
        default            { $known = $false }
    }
    if (-not $known) { $out += "$($row.DisplayName) -- SKIP: profile '$($row.Profile)' needs console"; continue }

    $notes = @()
    if ($row.GroupScope) {
        $grps = @(); $missing = @()
        foreach ($g in ($row.GroupScope -split '\|')) {
            if ($g -like 'UNRESOLVED:*') { $missing += $g; continue }
            $found = @(Get-SCOMGroup -DisplayName $g -ErrorAction SilentlyContinue)[0]
            if ($found) { $grps += $found } else { $missing += $g }
        }
        if ($grps) { $p.GroupScope = $grps }
        if ($missing) { $notes += "groups not found: $($missing -join ', ')" }
    }
    if ($row.TaskScope) {
        $tsk = @(); $missingT = @()
        foreach ($t in ($row.TaskScope -split '\|')) {
            if ($t -like 'UNRESOLVED:*') { $missingT += $t; continue }
            $found = @(Get-SCOMTask -Name $t -ErrorAction SilentlyContinue)[0]
            if ($found) { $tsk += $found } else { $missingT += $t }
        }
        if ($tsk) { $p.TaskScope = $tsk }
        if ($missingT) { $notes += "tasks not found: $($missingT.Count)" }
    }
    if ([int]$row.Views -gt 0 -or [int]$row.Dashboards -gt 0) { $notes += "has custom view/dashboard scope - set in console" }
    $noteText = if ($notes) { ' [' + ($notes -join '; ') + ']' } else { '' }

    $customDone++
    if ($DryRun) {
        $out += "$($row.DisplayName) -- DRYRUN: would create $($row.Profile), $($users.Count) members, $(@($p.GroupScope).Count) groups, $(@($p.TaskScope).Count) tasks$noteText"
        continue
    }
    try {
        Add-SCOMUserRole @p | Out-Null
        $out += "$($row.DisplayName) -- CREATED$noteText"
    } catch { $out += "$($row.DisplayName) -- ERROR: $($_.Exception.Message)$noteText" }
}

$mode = 'LIVE'; if ($DryRun) { $mode = 'DRYRUN' }
$log = 'C:\Temp\ImportUserRoles_' + $mode + '_' + (Get-Date -Format HHmm) + '.txt'
New-Item -ItemType Directory -Path C:\Temp -Force | Out-Null
$out | Out-File $log
Write-Host ('Log: ' + $log)
notepad $log
