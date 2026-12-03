<#
  Run on a management server in the NEW management group AFTER Import-UserRoles.ps1 has created the roles.
  Adds view / dashboard / console task scope to each custom role by ID.
  Tries all IDs for a role in one update; if that fails, adds one at a time and logs IDs not found on the new MG.
  Safe to re-run: IDs already on the role are skipped.

  Examples:
    .\Set-UserRoleViews.ps1 -DryRun
    .\Set-UserRoleViews.ps1 -Only 'Example Read-Only Operator'
    .\Set-UserRoleViews.ps1
#>
param(
    [string]$CsvPath = 'C:\Temp\UserRoles_Export.csv',
    [switch]$DryRun,
    [string]$Only
)
Import-Module OperationsManager -ErrorAction Stop

function Get-Role($name) { Get-SCOMUserRole | Where-Object { $_.Name -eq $name } | Select-Object -First 1 }
function Split-Ids($s) { if ($s) { @($s -split '\|' | Where-Object { $_.Trim() }) } else { @() } }

function Add-Items($roleName, $kind, $items) {
    # $items: list of scriptblocks-free descriptors: @{ Id = guid; Inc = bool }
    $role = Get-Role $roleName
    $todo = @()
    foreach ($it in $items) {
        switch ($kind) {
            'View'      { if (-not (@($role.Scope.Views) | Where-Object { $_.First -eq $it.Id })) { $todo += $it } }
            'Dashboard' { if (@($role.Scope.DashboardReferences) -notcontains $it.Id) { $todo += $it } }
            'Console'   { if (@($role.Scope.ConsoleTasks) -notcontains $it.Id) { $todo += $it } }
        }
    }
    if (-not $todo) { return @{ Added = 0; Failed = @() } }

    function Add-One($role, $kind, $it) {
        switch ($kind) {
            'View'      { $role.Scope.Views.Add((New-Object 'Microsoft.EnterpriseManagement.Common.Pair[System.Guid,System.Boolean]' ($it.Id, $it.Inc))) }
            'Dashboard' { $role.Scope.DashboardReferences.Add($it.Id) }
            'Console'   { $role.Scope.ConsoleTasks.Add($it.Id) }
        }
    }

    # Batch attempt
    try {
        foreach ($it in $todo) { Add-One $role $kind $it }
        $role.Update()
        return @{ Added = $todo.Count; Failed = @() }
    } catch { }

    # One at a time
    $added = 0; $failed = @()
    foreach ($it in $todo) {
        $role = Get-Role $roleName
        try { Add-One $role $kind $it; $role.Update(); $added++ }
        catch { $failed += '' + $it.Id }
    }
    return @{ Added = $added; Failed = $failed }
}

$rows = Import-Csv $CsvPath | Where-Object { $_.IsSystem -eq 'False' }
if ($Only) { $rows = $rows | Where-Object { $_.DisplayName -eq $Only -or $_.Name -eq $Only } }

$out = @()
foreach ($row in $rows) {
    $views = foreach ($v in (Split-Ids $row.ViewIds)) { $p = $v -split ':'; @{ Id = [guid]$p[0]; Inc = [bool]::Parse($p[1]) } }
    $dash  = foreach ($d in (Split-Ids $row.DashboardIds)) { @{ Id = [guid]$d; Inc = $false } }
    $ct    = foreach ($c in (Split-Ids $row.ConsoleTaskIds)) { @{ Id = [guid]$c; Inc = $false } }

    $role = Get-Role $row.Name
    if (-not $role) { $out += $row.DisplayName + ' -- SKIP: role not on new MG (run Import-UserRoles first)'; continue }

    if ($DryRun) {
        $out += $row.DisplayName + ' -- DRYRUN: views ' + @($views).Count + ', dashboards ' + @($dash).Count + ', console tasks ' + @($ct).Count
        continue
    }

    $line = $row.DisplayName + ' --'
    foreach ($pair in @(@('View', $views), @('Dashboard', $dash), @('Console', $ct))) {
        $kind = $pair[0]; $items = @($pair[1])
        if (-not $items) { continue }
        $r = Add-Items $row.Name $kind $items
        $line += ' ' + $kind + ' +' + $r.Added
        if ($r.Failed) { $line += ' (not found: ' + ($r.Failed -join ',') + ')' }
    }
    $out += $line
}

$mode = 'LIVE'; if ($DryRun) { $mode = 'DRYRUN' }
$log = 'C:\Temp\SetUserRoleViews_' + $mode + '_' + (Get-Date -Format HHmm) + '.txt'
$out | Out-File $log
notepad $log
