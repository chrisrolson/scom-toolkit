# Fix-MPReferences.ps1 - run on a management server in the NEW management group
# Input: the export folder from Export-SCOM2022.ps1. Writes fixed copies to MPs\Unsealed_Fixed.
# - Lowers reference versions to what's installed on 2025 (same PublicKeyToken)
# - Removes references to MISSING MPs that nothing in the file uses (stale)
# - Reports missing references that ARE in use (need the MP imported, or the element removed)
param([Parameter(Mandatory)][string]$ExportRoot)

Import-Module OperationsManager
$src = Join-Path $ExportRoot 'MPs\Unsealed'
$out = Join-Path $ExportRoot 'MPs\Unsealed_Fixed'
$null = New-Item -ItemType Directory -Force -Path $out
$have = @{}; Get-SCOMManagementPack | % { $have[$_.Name] = $_.Version }

$report = foreach ($f in Get-ChildItem "$src\*.xml") {
  $x = [xml](Get-Content $f.FullName -Raw)
  foreach ($r in @($x.ManagementPack.Manifest.References.Reference)) {
    $used = $x.OuterXml -match [regex]::Escape("$($r.Alias)!")
    if (-not $have.ContainsKey($r.ID)) {
      if (-not $used) {
        [void]$r.ParentNode.RemoveChild($r)
        [pscustomobject]@{ File = $f.Name; MP = $r.ID; Action = 'Removed (unused)'; Detail = $r.Version }
      } else {
        [pscustomobject]@{ File = $f.Name; MP = $r.ID; Action = 'IN USE - MISSING'; Detail = $r.Version }
      }
    } elseif ($have[$r.ID] -lt [version]$r.Version) {
      [pscustomobject]@{ File = $f.Name; MP = $r.ID; Action = 'Version lowered'; Detail = "$($r.Version) -> $($have[$r.ID])" }
      $r.Version = "$($have[$r.ID])"
    }
  }
  $x.Save((Join-Path $out $f.Name))
}

$report | Export-Csv (Join-Path $ExportRoot 'MP_Reference_Fixes.csv') -NoTypeInformation
$report | Group Action | Select Count, Name | Format-Table -AutoSize
$report | ? Action -eq 'IN USE - MISSING' | Sort File | Format-Table File, MP, Detail -AutoSize
