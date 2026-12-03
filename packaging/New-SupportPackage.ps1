<#
  Builds a clean folder of results to send to a support vendor. Originals are not changed.
  Expects the collected files under -Root (for example one subfolder per server).

  Copies ONLY these result files (everything else is left out):
    *_StorageCapacity_Results.txt    *_DiskLatency.csv
    *_OpsMgrLogCoverage.txt          *_ErrorLog_CaptureWindow.txt
    DomainAuth_*.zip                 SqlConn_*.zip
    Capture_*.zip                    *_ArchivedLogs\*  (if any)

  Run folders with no zip (zip deleted) are zipped into _Send automatically.

  Skips:
    - Zips older than -Since (earlier rounds already sent)
    - SqlConn runs whose label names a different account than SqlLogin (mislabeled runs)
    - Duplicate copies of the same file

  Cleans script notes out of the text (results are not changed):
    - "Label :" line and "MANUAL:" note in SqlConn_Results.txt (inside each SqlConn zip)
    - The comment header at the top of each *_StorageCapacity_Results.txt

  Output: <Root>\_Send\   (upload everything in it)
  Run:    .\New-SupportPackage.ps1 -Root C:\Temp\Collect -Since 2026-01-01
#>
param(
    [Parameter(Mandatory)][string]$Root,
    [datetime]$Since = (Get-Date).Date.AddDays(-7)   # skip zips older than this
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

if (-not (Test-Path -LiteralPath $Root)) { throw "Folder not found: $Root" }
$send = Join-Path $Root '_Send'
if (Test-Path -LiteralPath $send) { Remove-Item -LiteralPath $send -Recurse -Force }
New-Item -ItemType Directory -Path $send -Force | Out-Null

$log  = New-Object System.Collections.Generic.List[object]
$seen = @{}
$sha  = [Security.Cryptography.SHA256]::Create()
function Note($file, $action) { $log.Add([pscustomobject]@{ File = $file; Action = $action }) }
function HashOf($path) { $s = [IO.File]::OpenRead($path); try { [BitConverter]::ToString($sha.ComputeHash($s)) } finally { $s.Dispose() } }

function Clean-SqlConnResults([string]$text) {
    $out = New-Object System.Collections.Generic.List[string]
    $drop = $false
    foreach ($l in ($text -split "`r?`n")) {
        if ($l -match '^Label\s*:') { continue }
        if ($l -match '^MANUAL:') { $drop = $true; continue }
        if ($drop -and $l -match '^\s+"') { continue }
        $drop = $false
        $out.Add($l)
    }
    return ($out -join "`r`n")
}

function Clean-SqlHeader([string]$text) {
    # Removes the first /* ... */ comment block (script header echoed by sqlcmd -e)
    return ([regex]::Replace($text, '(?s)\A(.*?)/\*.*?\*/\s*', '$1', 1))
}

function Read-Entry($entry) { $sr = New-Object IO.StreamReader($entry.Open(), $true); try { $sr.ReadToEnd() } finally { $sr.Dispose() } }
function Write-Entry($zip, $name, $text) {
    $e = $zip.CreateEntry($name)
    $sw = New-Object IO.StreamWriter($e.Open(), (New-Object Text.UTF8Encoding($false)))
    try { $sw.Write($text) } finally { $sw.Dispose() }
}

# Run folders whose zip was deleted: zip them into _Staging so they are handled like the original zips
$stage = Join-Path $Root '_Staging'
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Path $stage -Force | Out-Null
$runDirs = Get-ChildItem -LiteralPath $Root -Recurse -Directory |
           Where-Object { $_.FullName -notmatch '\\_(Send|Bundle|Split|Staging)(\\|$)' -and
                          ($_.Name -like 'SqlConn_*' -or $_.Name -like 'DomainAuth_*' -or $_.Name -like 'Capture_*') }
foreach ($d in $runDirs) {
    if (Test-Path -LiteralPath ($d.FullName + '.zip')) { continue }
    $z = Join-Path $stage ($d.Name + '.zip')
    if (Test-Path -LiteralPath $z) { continue }
    Write-Host "Zipping folder $($d.Name) ..."
    [IO.Compression.ZipFile]::CreateFromDirectory($d.FullName, $z, [IO.Compression.CompressionLevel]::Optimal, $false)
    (Get-Item -LiteralPath $z).LastWriteTime = $d.LastWriteTime
}

$all = Get-ChildItem -LiteralPath $Root -Recurse -File |
       Where-Object { $_.FullName -notmatch '\\_(Send|Bundle|Split)\\' } |
       Sort-Object LastWriteTime -Descending

$textPatterns = '*_StorageCapacity_Results.txt', '*_DiskLatency.csv', '*_OpsMgrLogCoverage.txt', '*_ErrorLog_CaptureWindow.txt'
$zipPatterns  = 'DomainAuth_*.zip', 'SqlConn_*.zip', 'Capture_*.zip'

foreach ($f in $all) {
    $isText = @($textPatterns | Where-Object { $f.Name -like $_ }).Count -gt 0
    $isZip  = @($zipPatterns  | Where-Object { $f.Name -like $_ }).Count -gt 0
    $isArch = $f.DirectoryName -like '*_ArchivedLogs'
    if (-not ($isText -or $isZip -or $isArch)) { continue }

    $h = $f.Name + '|' + (HashOf $f.FullName)   # duplicate = same name AND same content
    if ($seen.ContainsKey($h)) { Note $f.Name ('Skipped: duplicate of ' + $seen[$h]); continue }
    $seen[$h] = $f.Name

    if ($isZip -and $f.LastWriteTime -lt $Since) { Note $f.Name ('Skipped: dated ' + $f.LastWriteTime.ToString('yyyy-MM-dd') + ', before ' + $Since.ToString('yyyy-MM-dd')); continue }

    if ($isArch) {
        $d = Join-Path $send $f.Directory.Name
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        Copy-Item -LiteralPath $f.FullName -Destination $d
        Note "$($f.Directory.Name)\$($f.Name)" 'Copied'
        continue
    }

    $dest = Join-Path $send $f.Name
    if (Test-Path -LiteralPath $dest) { Note $f.Name 'Skipped: same name already copied (older copy)'; continue }

    if ($f.Name -like '*_StorageCapacity_Results.txt') {
        $t = [IO.File]::ReadAllText($f.FullName)
        [IO.File]::WriteAllText($dest, (Clean-SqlHeader $t), (New-Object Text.UTF8Encoding($false)))
        Note $f.Name 'Copied, script header removed'
        continue
    }

    if ($f.Name -like 'SqlConn_*.zip') {
        # Check label vs SqlLogin before copying
        $zr = [IO.Compression.ZipFile]::OpenRead($f.FullName)
        try {
            $res = $zr.Entries | Where-Object Name -eq 'SqlConn_Results.txt' | Select-Object -First 1
            $txt = if ($res) { Read-Entry $res } else { '' }
        } finally { $zr.Dispose() }
        $label = if ($txt -match '(?m)^Label\s*:\s*(\S+)') { $Matches[1] } else { '' }
        $logins = @([regex]::Matches($txt, '(?m)^SqlLogin\s*:\s*(\S+)') | ForEach-Object { $_.Groups[1].Value })
        if ($label) {
            $acct = ($label -split '_')[0]
            if (-not ($logins | Where-Object { $_ -like "*\$acct" })) {
                Note $f.Name ("Skipped: label '$label' but SqlLogin is " + (($logins | Select-Object -Unique) -join ', ') + ' - rerun this account')
                continue
            }
        }
        Copy-Item -LiteralPath $f.FullName -Destination $dest
        $z = [IO.Compression.ZipFile]::Open($dest, 'Update')
        try {
            $e = $z.Entries | Where-Object Name -eq 'SqlConn_Results.txt' | Select-Object -First 1
            if ($e) { $name = $e.FullName; $e.Delete(); Write-Entry $z $name (Clean-SqlConnResults $txt) }
        } finally { $z.Dispose() }
        Note $f.Name ('Copied, label/MANUAL lines removed. SqlLogin: ' + (($logins | Select-Object -Unique) -join ', '))
        continue
    }

    Copy-Item -LiteralPath $f.FullName -Destination $dest
    Note $f.Name 'Copied'
}

# Summary: how many of each expected result type made it into the send folder
$have = Get-ChildItem -LiteralPath $send -Recurse -File
$checks = $textPatterns + $zipPatterns

Write-Host ''
$log | Format-Table -AutoSize -Wrap
Write-Host 'Checklist:'
foreach ($k in $checks) {
    $n = @($have | Where-Object { $_.Name -like $k }).Count
    Write-Host ('  ' + $(if ($n) { "[OK x$n]  " } else { '[NONE]    ' }) + $k)
}
$mb = [math]::Round((($have | Measure-Object Length -Sum).Sum) / 1MB, 1)
Write-Host ''
Write-Host "Send folder: $send  ($($have.Count) files, $mb MB)"
$log | Export-Csv -LiteralPath (Join-Path $Root '_Send_Log.csv') -NoTypeInformation
Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
