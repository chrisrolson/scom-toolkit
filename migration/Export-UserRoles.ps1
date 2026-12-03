<#
  Run on a management server in the OLD management group. Read-only.
  Exports every user role with profile, members, group/task scope (by NAME),
  plus view / dashboard / console task scope (by ID - MP element IDs match across MGs).
  Output: C:\Temp\UserRoles_Export.csv
#>
Import-Module OperationsManager -ErrorAction Stop
New-Item -ItemType Directory -Path C:\Temp -Force | Out-Null

$rows = foreach ($r in Get-SCOMUserRole) {
    $groups = @()
    foreach ($id in @($r.Scope.Objects)) {
        $inst = Get-SCOMClassInstance -Id $id -ErrorAction SilentlyContinue
        if ($inst) { $groups += $inst.DisplayName } else { $groups += "UNRESOLVED:$id" }
    }
    $tasks = @()
    foreach ($id in @($r.Scope.NonCredentialTasks) + @($r.Scope.CredentialTasks)) {
        $t = Get-SCOMTask -Id $id -ErrorAction SilentlyContinue
        if ($t) { $tasks += $t.Name } else { $tasks += "UNRESOLVED:$id" }
    }
    $viewIds = @($r.Scope.Views) | ForEach-Object { '' + $_.First + ':' + $_.Second }
    $dashIds = @($r.Scope.DashboardReferences) | ForEach-Object { '' + $_ }
    $ctIds   = @($r.Scope.ConsoleTasks) | ForEach-Object { '' + $_ }

    [pscustomobject]@{
        Name           = $r.Name
        DisplayName    = $r.DisplayName
        Description    = $r.Description
        IsSystem       = $r.IsSystem
        Profile        = $r.Profile
        Users          = (@($r.Users) -join ';')
        GroupScope     = ($groups -join '|')
        TaskScope      = ($tasks -join '|')
        Views          = @($r.Scope.Views).Count
        Dashboards     = @($r.Scope.DashboardReferences).Count
        ViewIds        = ($viewIds -join '|')
        DashboardIds   = ($dashIds -join '|')
        ConsoleTaskIds = ($ctIds -join '|')
    }
}

$rows | Export-Csv C:\Temp\UserRoles_Export.csv -NoTypeInformation

$custom = @($rows | Where-Object { $_.IsSystem -eq $false }).Count
Write-Host ('Exported ' + @($rows).Count + ' roles (' + $custom + ' custom) to C:\Temp\UserRoles_Export.csv')
$rows | Group-Object Profile | Select-Object Name, Count | Format-Table -AutoSize
