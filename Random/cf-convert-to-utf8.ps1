<#
.SYNOPSIS
    Finds ColdFusion and web files saved as windows-1252 (Latin-1) and converts them to UTF-8.

.DESCRIPTION
    Use this when ColdFusion runs with -Dfile.encoding=UTF-8: it then reads every .cfm/.cfc file
    without a BOM or cfprocessingdirective as UTF-8, so files saved as windows-1252 show
    accented letters as the replacement character.

    Report only by default: nothing is changed unless you pass -Apply.

    Each file gets one status:
      ascii            Plain ASCII. Already valid UTF-8; left alone.
      utf8 / utf8-bom  Already UTF-8; left alone.
      legacy           Not valid UTF-8: treated as windows-1252 and converted with -Apply.
      mixed            Contains both UTF-8 sequences and invalid bytes. Never converted:
                       converting would garble the UTF-8 part. Fix by hand.
      check-directive  UTF-8 file that declares a Latin-1 pageencoding: ColdFusion misreads it.
                       Never changed automatically. Fix the directive by hand.

    With -Apply, every converted file is first copied to the backup folder (same relative
    path), then rewritten as UTF-8 without a BOM. Line endings and everything else stay as is.
    With -FixDirectives, Latin-1 values in a converted file's
    <cfprocessingdirective pageencoding=...> and <meta ... charset=...> become utf-8.
    <cfcontent ... charset=...> is only reported: it controls the output, which still works.

    Runs on Windows PowerShell 5.1 and PowerShell 7.

.EXAMPLE
    .\cf-convert-to-utf8.ps1 -Path T:\ColdFusion2023\cfusion\wwwroot\francais
    Report only.

.EXAMPLE
    .\cf-convert-to-utf8.ps1 -Path T:\sites\census01 -Apply -FixDirectives -ReportPath C:\temp\census01-encoding.csv
    Convert, back up originals, fix directives, save a CSV report.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Path,

    [string[]]$Include = @('*.cfm', '*.cfc', '*.cfml', '*.htm', '*.html'),

    [switch]$Apply,

    [switch]$FixDirectives,

    [string]$BackupDir,

    [string]$ReportPath,

    [int]$SourceCodePage = 1252
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

# PowerShell 7 (.NET Core) needs this for code page 1252; Windows PowerShell 5.1 has it built in.
try { [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance) } catch { }

$sourceEncoding = [System.Text.Encoding]::GetEncoding($SourceCodePage)
$strictUtf8     = New-Object System.Text.UTF8Encoding($false, $true)   # throws on invalid bytes
$utf8NoBom      = New-Object System.Text.UTF8Encoding($false)

$legacyCharsets = '^(iso-?8859-?1|iso8859_1|iso-?8859-?15|latin-?1|l1|windows-?1252|cp-?1252|x-ansi|ansi)$'
$rxPageEncoding = '(?i)(<cfprocessingdirective\b[^>]*?\bpageencoding\s*=\s*["''])([^"'']+)(["''])'
$rxMetaCharset  = '(?i)(<meta\b[^>]*?\bcharset\s*=\s*["'']?)([A-Za-z0-9_-]+)'
$rxCfcontent    = '(?i)<cfcontent\b[^>]*?\bcharset\s*=\s*([A-Za-z0-9_-]+)'

$root = (Resolve-Path -LiteralPath $Path).ProviderPath.TrimEnd('\', '/')
if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw "Not a folder: $Path" }

if (-not $BackupDir) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $BackupDir = Join-Path (Split-Path $root -Parent) ((Split-Path $root -Leaf) + "-encoding-backup-$stamp")
}

function Test-HasUtf8Sequence([byte[]]$b) {
    # True if the bytes contain at least one well-formed 2- or 3-byte UTF-8 sequence.
    for ($i = 0; $i -lt $b.Length - 1; $i++) {
        $c = $b[$i]
        if ($c -ge 0xC2 -and $c -le 0xDF) {
            if (($b[$i + 1] -band 0xC0) -eq 0x80) { return $true }
        }
        elseif ($c -ge 0xE0 -and $c -le 0xEF -and $i -lt $b.Length - 2) {
            if ((($b[$i + 1] -band 0xC0) -eq 0x80) -and (($b[$i + 2] -band 0xC0) -eq 0x80)) { return $true }
        }
    }
    return $false
}

function Get-FileEncodingStatus([byte[]]$b) {
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return 'utf8-bom' }
    try {
        $text = $strictUtf8.GetString($b)
        if ($text.Length -eq $b.Length) { return 'ascii' }
        return 'utf8'
    }
    catch {
        if (Test-HasUtf8Sequence $b) { return 'mixed' }
        return 'legacy'
    }
}

function Get-Declared([string]$text) {
    $found = @()
    foreach ($m in [regex]::Matches($text, $rxPageEncoding)) { $found += "pageencoding=$($m.Groups[2].Value)" }
    foreach ($m in [regex]::Matches($text, $rxMetaCharset))  { $found += "meta=$($m.Groups[2].Value)" }
    foreach ($m in [regex]::Matches($text, $rxCfcontent))    { $found += "cfcontent=$($m.Groups[1].Value)" }
    return ($found -join '; ')
}

function Set-Utf8Directives([string]$text) {
    $fix = {
        param($m)
        if ($m.Groups[2].Value -match $legacyCharsets) { $m.Groups[1].Value + 'utf-8' + $(if ($m.Groups.Count -gt 3) { $m.Groups[3].Value } else { '' }) }
        else { $m.Value }
    }
    $text = [regex]::Replace($text, $rxPageEncoding, $fix)
    $text = [regex]::Replace($text, $rxMetaCharset, $fix)
    return $text
}

$files = Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object {
    $name = $_.Name
    ($Include | Where-Object { $name -like $_ }) -and -not $_.FullName.StartsWith($BackupDir, [StringComparison]::OrdinalIgnoreCase)
}

$results = foreach ($f in $files) {
    $relative = $f.FullName.Substring($root.Length).TrimStart('\', '/')
    $bytes    = [System.IO.File]::ReadAllBytes($f.FullName)
    $status   = Get-FileEncodingStatus $bytes
    $text     = if ($status -eq 'legacy' -or $status -eq 'mixed') { $sourceEncoding.GetString($bytes) } else { $utf8NoBom.GetString($bytes) }
    $declared = Get-Declared $text
    $action   = ''

    if ($status -eq 'utf8' -and ([regex]::Matches($text, $rxPageEncoding) | Where-Object { $_.Groups[2].Value -match $legacyCharsets })) {
        $status = 'check-directive'
    }

    switch ($status) {
        'legacy' {
            if ($Apply) {
                $backup = Join-Path $BackupDir $relative
                New-Item -ItemType Directory -Force -Path (Split-Path $backup -Parent) | Out-Null
                [System.IO.File]::WriteAllBytes($backup, $bytes)
                $newText = if ($FixDirectives) { Set-Utf8Directives $text } else { $text }
                [System.IO.File]::WriteAllBytes($f.FullName, $utf8NoBom.GetBytes($newText))
                $action = 'converted'
                if ($FixDirectives -and $newText -ne $text) { $action = 'converted, directives fixed' }
            }
            else { $action = 'would convert' }
            if (-not $FixDirectives -and ([regex]::Matches($text, $rxPageEncoding) | Where-Object { $_.Groups[2].Value -match $legacyCharsets })) {
                $action += '; Latin-1 pageencoding left in place (use -FixDirectives)'
            }
        }
        'mixed'           { $action = 'skipped: fix by hand' }
        'check-directive' { $action = 'skipped: UTF-8 file declares a Latin-1 pageencoding' }
        default           { $action = '' }
    }

    [pscustomobject]@{ File = $relative; Status = $status; Declared = $declared; Action = $action }
}
$results = @($results)

$results | Where-Object { $_.Status -notin @('ascii', 'utf8', 'utf8-bom') -or $_.Declared } |
    Format-Table -AutoSize -Wrap | Out-String -Width 4096 | Write-Host

if ($ReportPath) {
    $results | Export-Csv -LiteralPath $ReportPath -NoTypeInformation -Encoding UTF8
    Write-Host "Report: $ReportPath"
}

$counts = $results | Group-Object Status | ForEach-Object { "$($_.Name)=$($_.Count)" }
Write-Host ("Scanned {0} files under {1}: {2}" -f $results.Count, $root, ($counts -join ', '))
if ($Apply) {
    $converted = @($results | Where-Object { $_.Action -like 'converted*' }).Count
    if ($converted -gt 0) {
        Write-Host "Converted $converted files. Originals: $BackupDir"
        Write-Host "Clear ColdFusion's compiled pages (cfusion\wwwroot\WEB-INF\cfclasses) so the changes take effect."
    }
}
elseif (@($results | Where-Object { $_.Status -eq 'legacy' }).Count -gt 0) {
    Write-Host 'Report only. Run again with -Apply (and -FixDirectives) to convert.'
}
