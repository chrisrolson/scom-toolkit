<#
  Splits Get-SqlStorageCapacity.sql results into one file per section, and summarizes
  disk latency CSVs, so each piece is small enough to read (or hand to a reviewer) whole.
  Read-only on the source folders.

  For each *_StorageCapacity_Results.txt under -Root:
    -> one file per section: <SERVER>_Storage_Section01.txt ... Section10.txt
       (each starts with the command that produced it)
  For each *_DiskLatency.csv:
    -> <SERVER>_DiskLatency_Summary.csv : per counter, sample count and
       max (latency) or min (free space), with latency also shown in ms

  Output: <Root>\_Split\
  Run:    .\Split-SqlResultsBySection.ps1 -Root C:\Temp\Collect
#>
param(
    [Parameter(Mandatory)][string]$Root
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Root)) { throw "Folder not found: $Root" }
$out = Join-Path $Root '_Split'
New-Item -ItemType Directory -Path $out -Force | Out-Null

# --- Storage capacity results: one file per section ---
$items = Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*_StorageCapacity_Results.txt' |
         Where-Object { $_.FullName -notlike '*\_Bundle\*' -and $_.FullName -notlike '*\_Split\*' }
foreach ($f in $items) {
    $server = ($f.Name -split '_')[0].ToUpper()
    $lines  = Get-Content -LiteralPath $f.FullName
    $chunks = [ordered]@{ '00' = New-Object System.Collections.Generic.List[string] }
    $key = '00'
    foreach ($l in $lines) {
        if ($l -match "^\s*PRINT\s+'=== Section (\d+)") { $key = '{0:D2}' -f [int]$Matches[1]; $chunks[$key] = New-Object System.Collections.Generic.List[string] }
        $chunks[$key].Add($l)
    }
    foreach ($k in $chunks.Keys) {
        if ($k -eq '00' -and -not ($chunks[$k] -join '').Trim()) { continue }
        $name = if ($k -eq '00') { "${server}_Storage_Header.txt" } else { "${server}_Storage_Section$k.txt" }
        $body = @("Source file: $($f.Name)", '') + $chunks[$k]
        Set-Content -LiteralPath (Join-Path $out $name) -Value $body -Encoding UTF8
    }
    Write-Host "$($f.Name) -> $($chunks.Count) files"
}

# --- Disk latency: summary per counter ---
$disk = Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*_DiskLatency.csv' |
        Where-Object { $_.FullName -notlike '*\_Bundle\*' -and $_.FullName -notlike '*\_Split\*' }
foreach ($f in $disk) {
    $server = ($f.Name -split '_')[0].ToUpper()
    $csv  = @(Import-Csv -LiteralPath $f.FullName)
    if (-not $csv) { Write-Host "$($f.Name) is empty"; continue }
    $cols = @($csv[0].PSObject.Properties.Name)
    $first = $csv[0].($cols[0]); $last = $csv[-1].($cols[0])
    $rows = foreach ($c in ($cols | Select-Object -Skip 1)) {
        $vals = @($csv | ForEach-Object { $_.$c } | Where-Object { $_ -match '^\s*-?[\d.]+([Ee][+-]?\d+)?\s*$' } | ForEach-Object { [double]$_ })
        if (-not $vals) { continue }
        $isFree = $c -like '*Free*'
        $v = if ($isFree) { ($vals | Measure-Object -Minimum).Minimum } else { ($vals | Measure-Object -Maximum).Maximum }
        [pscustomobject]@{
            Counter  = $c
            Samples  = $vals.Count
            Stat     = $(if ($isFree) { 'Min' } else { 'Max' })
            Value    = $v
            Value_ms = $(if ($c -like '*sec/*') { [math]::Round($v * 1000, 2) } else { '' })
            FirstSample = $first
            LastSample  = $last
        }
    }
    $rows | Export-Csv -LiteralPath (Join-Path $out "${server}_DiskLatency_Summary.csv") -NoTypeInformation
    Write-Host "$($f.Name) -> ${server}_DiskLatency_Summary.csv ($(@($rows).Count) counters)"
}

Write-Host ''
Get-ChildItem -LiteralPath $out | Sort-Object Name | Format-Table Name, @{n='KB';e={[math]::Round($_.Length/1KB,1)}} -AutoSize
