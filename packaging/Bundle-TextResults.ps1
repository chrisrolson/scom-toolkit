<#
  Bundles every text result (.txt, .csv, .log) under a folder into one file for review.
  Read-only on the source folders.

  Expects one subfolder per server, for example:
    C:\Temp\Collect\MS01\
    C:\Temp\Collect\MS02\
    C:\Temp\Collect\SQL01\

  - Reads loose files AND the text files inside any .zip (zips are not extracted to disk).
  - Skips .evtx, .blg, images, and the scripts themselves (.ps1, .sql, .ps1.txt, .sql.txt).
  - Skips exact duplicates (a run folder and its zip hold the same files).

  Output (in <Root>\_Bundle):
    TextResults_Bundle.txt   every file, each under a header naming its server and path
    TextResults_Index.csv    one row per file: server, path, size, last write, included or skipped
    TextResults_Bundle.zip   both of the above

  Example:
    .\Bundle-TextResults.ps1 -Root C:\Temp\Collect
#>
param(
    [Parameter(Mandatory)][string]$Root,
    [string[]]$Extensions = @('.txt', '.csv', '.log')
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$Root   = (Resolve-Path $Root).Path.TrimEnd('\')
$outDir = Join-Path $Root '_Bundle'
New-Item -ItemType Directory $outDir -Force | Out-Null
$bundle = Join-Path $outDir 'TextResults_Bundle.txt'
$index  = Join-Path $outDir 'TextResults_Index.csv'

$sha    = [Security.Cryptography.SHA256]::Create()
$seen   = @{}
$rows   = New-Object System.Collections.Generic.List[object]
$writer = New-Object IO.StreamWriter($bundle, $false, (New-Object Text.UTF8Encoding($false)))

function Test-Wanted([string]$name) {
    $n = $name.ToLower()
    if ($n -match '\.(ps1|sql)(\.txt)?$') { return $false }
    foreach ($e in $Extensions) { if ($n.EndsWith($e)) { return $true } }
    return $false
}

function Add-Text([string]$server, [string]$path, [byte[]]$bytes, [datetime]$time) {
    $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', ''
    $row = [pscustomobject]@{ Server = $server; Path = $path; Bytes = $bytes.Length
                              LastWrite = $time.ToString('yyyy-MM-dd HH:mm:ss'); Status = '' }
    if ($seen.ContainsKey($hash)) {
        $row.Status = 'Skipped: duplicate of ' + $seen[$hash]
    } else {
        $seen[$hash] = $server + '\' + $path
        $ms = New-Object IO.MemoryStream(, $bytes)
        $sr = New-Object IO.StreamReader($ms, [Text.Encoding]::Default, $true)
        $text = $sr.ReadToEnd(); $sr.Dispose()
        $writer.WriteLine('#' * 100)
        $writer.WriteLine('# Server : ' + $server)
        $writer.WriteLine('# File   : ' + $path)
        $writer.WriteLine('# Size   : ' + $bytes.Length + ' bytes   Last write: ' + $row.LastWrite)
        $writer.WriteLine('#' * 100)
        $writer.WriteLine($text.TrimEnd())
        $writer.WriteLine('')
        $row.Status = 'Included'
    }
    $rows.Add($row)
}

$servers = Get-ChildItem $Root -Directory | Where-Object { $_.Name -ne '_Bundle' } | Sort-Object Name
foreach ($s in $servers) {
    $base = $s.FullName
    foreach ($f in (Get-ChildItem $base -Recurse -File | Sort-Object FullName)) {
        $rel = $f.FullName.Substring($base.Length).TrimStart('\')
        if ($f.Extension -eq '.zip') {
            try {
                $zip = [IO.Compression.ZipFile]::OpenRead($f.FullName)
                foreach ($en in ($zip.Entries | Sort-Object FullName)) {
                    if (-not $en.Name -or -not (Test-Wanted $en.Name)) { continue }
                    $st = $en.Open(); $ms = New-Object IO.MemoryStream
                    $st.CopyTo($ms); $st.Dispose()
                    Add-Text $s.Name ($rel + ' > ' + $en.FullName) $ms.ToArray() $en.LastWriteTime.LocalDateTime
                }
                $zip.Dispose()
            } catch {
                $rows.Add([pscustomobject]@{ Server = $s.Name; Path = $rel; Bytes = $f.Length
                    LastWrite = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'); Status = 'Skipped: zip unreadable - ' + $_.Exception.Message })
            }
        } elseif (Test-Wanted $f.Name) {
            Add-Text $s.Name $rel ([IO.File]::ReadAllBytes($f.FullName)) $f.LastWriteTime
        }
    }
}
$writer.Dispose()

$rows | Export-Csv $index -NoTypeInformation
$zipOut = Join-Path $outDir 'TextResults_Bundle.zip'
Compress-Archive -Path $bundle, $index -DestinationPath $zipOut -Force

$inc = @($rows | Where-Object Status -eq 'Included').Count
$dup = @($rows | Where-Object Status -like 'Skipped: duplicate*').Count
$bad = @($rows | Where-Object Status -like 'Skipped: zip*').Count
Write-Host ''
Write-Host ('Servers        : ' + (($servers.Name) -join ', '))
Write-Host ('Files included : ' + $inc)
Write-Host ('Duplicates     : ' + $dup)
Write-Host ('Unreadable zips: ' + $bad)
Write-Host ('Bundle         : ' + $bundle + '  (' + [math]::Round((Get-Item $bundle).Length / 1MB, 2) + ' MB)')
Write-Host ('Send this      : ' + $zipOut + '  (' + [math]::Round((Get-Item $zipOut).Length / 1MB, 2) + ' MB)')
