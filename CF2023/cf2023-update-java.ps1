<#
.SYNOPSIS
    Downloads Adobe's JDK zip, unpacks it, and points ColdFusion 2023's jvm.config at it.

.DESCRIPTION
    Windows counterpart of cf2023-update-java.sh. Target: Windows Server, ColdFusion 2023.

    1. Downloads the JDK zip from Adobe (kept in -DownloadDir; skipped if already there).
    2. Unpacks it to -JavaHomeDir (skipped if java.exe is already there).
    3. Checks that java -version reports -JavaVersion.
    4. Backs up jvm.config to jvm.config.bak.<timestamp> and sets java.home.
    5. With -Restart, restarts the instance's Windows service.

    Running it again changes nothing once jvm.config already points at the new JDK.
    Runs on Windows PowerShell 5.1 and PowerShell 7. Run from an elevated prompt.

.EXAMPLE
    .\cf2023-update-java.ps1
    Install to C:\Java\jdk-17.0.21.1 and update cfusion's jvm.config.

.EXAMPLE
    .\cf2023-update-java.ps1 -CFHome T:\ColdFusion2023 -Restart
    Same, for ColdFusion installed on T:, then restart the service.

.EXAMPLE
    .\cf2023-update-java.ps1 -CFInstance instance2 -ServiceName "ColdFusion 2023 Application Server instance2"
    Update another instance (run once per instance).
#>
[CmdletBinding()]
param(
    [string]$JavaVersion = '17.0.21.1',
    [string]$JavaUrl,                         # default built from -JavaVersion below
    [string]$JavaSha256 = '',                 # optional: expected sha256 of the zip
    [string]$DownloadDir = 'C:\Installers\Java',
    [string]$JavaHomeDir,                     # default C:\Java\jdk-<version>
    [string]$CFHome = 'C:\ColdFusion2023',
    [string]$CFInstance = 'cfusion',
    [string]$ServiceName,                     # default derived from -CFInstance
    [switch]$Restart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'      # Invoke-WebRequest is far slower with the progress bar

if (-not $JavaUrl) {
    $folder = 'java' + ($JavaVersion -replace '\.', '')
    $major  = $JavaVersion.Split('.')[0]
    $JavaUrl = "https://cfdownload.adobe.com/pub/adobe/coldfusion/java/java$major/$folder/jdk-${JavaVersion}_windows-x64_bin.zip"
}
if (-not $JavaHomeDir) { $JavaHomeDir = "C:\Java\jdk-$JavaVersion" }
if (-not $ServiceName) {
    $ServiceName = if ($CFInstance -eq 'cfusion') { 'ColdFusion 2023 Application Server' }
                   else { "ColdFusion 2023 Application Server $CFInstance" }
}

$JvmConfig = Join-Path $CFHome "$CFInstance\bin\jvm.config"
$ZipFile   = Join-Path $DownloadDir ([IO.Path]::GetFileName(([Uri]$JavaUrl).AbsolutePath))

function Log([string]$Message) { Write-Host ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) }
function Die([string]$Message) { Log "ERROR: $Message"; exit 1 }

function Test-Zip([string]$File) {
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $z = [IO.Compression.ZipFile]::OpenRead($File)
        $ok = $z.Entries.Count -gt 0
        $z.Dispose()
        return $ok
    } catch { return $false }
}

# ---- Preflight ----------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Die 'Run from an elevated (Administrator) PowerShell prompt.'
}
if (-not (Test-Path -LiteralPath $JvmConfig -PathType Leaf)) {
    Die "ColdFusion 2023 jvm.config not found at $JvmConfig (check -CFHome / -CFInstance)."
}
# Windows PowerShell 5.1 may default to TLS 1.0
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ---- 1. Download --------------------------------------------------------------
New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null
if ((Test-Path -LiteralPath $ZipFile) -and (Test-Zip $ZipFile)) {
    Log "Zip already downloaded: $ZipFile"
} else {
    Log "Downloading $JavaUrl"
    $part = "$ZipFile.part"
    $done = $false
    for ($i = 1; $i -le 3 -and -not $done; $i++) {
        try {
            Invoke-WebRequest -Uri $JavaUrl -OutFile $part -UseBasicParsing -TimeoutSec 600
            $done = $true
        } catch {
            Log "Attempt $i failed: $($_.Exception.Message)"
            Start-Sleep -Seconds 5
        }
    }
    if (-not $done) { Remove-Item -LiteralPath $part -ErrorAction SilentlyContinue; Die 'Download failed.' }
    Move-Item -LiteralPath $part -Destination $ZipFile -Force
}

if ($JavaSha256) {
    $actual = (Get-FileHash -LiteralPath $ZipFile -Algorithm SHA256).Hash
    if ($actual -ne $JavaSha256.ToUpper()) { Die "Checksum mismatch: got $actual." }
    Log 'sha256 verified.'
}
if (-not (Test-Zip $ZipFile)) { Die 'Zip failed integrity check (corrupt download?).' }

# ---- 2. Install (unpack) ------------------------------------------------------
$JavaExe = Join-Path $JavaHomeDir 'bin\java.exe'
if (Test-Path -LiteralPath $JavaExe) {
    Log "Already unpacked at $JavaHomeDir"
} else {
    if (Test-Path -LiteralPath $JavaHomeDir) { Die "$JavaHomeDir exists but has no bin\java.exe - remove it or pick another -JavaHomeDir." }
    $stage = Join-Path ([IO.Path]::GetTempPath()) ("jdk-stage-" + [Guid]::NewGuid().ToString('N'))
    try {
        Log "Unpacking to $JavaHomeDir"
        Expand-Archive -LiteralPath $ZipFile -DestinationPath $stage -Force
        # Java home inside the zip = the folder containing bin\java.exe
        $found = Get-ChildItem -LiteralPath $stage -Recurse -Filter java.exe |
                 Where-Object { $_.Directory.Name -eq 'bin' } | Select-Object -First 1
        if (-not $found) { Die "Couldn't find bin\java.exe inside the zip." }
        $pkgHome = $found.Directory.Parent.FullName
        $parent = Split-Path -Parent $JavaHomeDir
        if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        Move-Item -LiteralPath $pkgHome -Destination $JavaHomeDir
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}
$NewJavaHome = (Resolve-Path -LiteralPath $JavaHomeDir).ProviderPath

# ---- 3. Sanity check ----------------------------------------------------------
if (-not (Test-Path -LiteralPath $JavaExe)) { Die "No java at $JavaExe" }
Log 'New Java:'
# java -version writes to stderr; go through cmd so PowerShell 5.1 doesn't treat it as an error
$versionOut = & cmd.exe /c "`"$JavaExe`" -version 2>&1"
$versionOut | ForEach-Object { Write-Host "    $_" }
if (-not (($versionOut -join "`n") -match [regex]::Escape("`"$JavaVersion`""))) {
    Log "WARNING: java -version doesn't report $JavaVersion - check the output above."
}

# ---- 4. Update jvm.config -----------------------------------------------------
# Forward slashes: jvm.config is read like a properties file, where a single backslash is an escape.
$NewValue = $NewJavaHome -replace '\\', '/'
$NewLine  = "java.home=$NewValue"

$text = [IO.File]::ReadAllText($JvmConfig)
$pattern = '(?m)^[ \t]*java\.home[ \t]*=(.*?)\r?$'
$m = [regex]::Match($text, $pattern)

function Normalize([string]$p) { ($p.Trim() -replace '\\\\', '/' -replace '\\', '/').TrimEnd('/').ToLowerInvariant() }
if ($m.Success -and (Normalize $m.Groups[1].Value) -eq (Normalize $NewValue)) {
    Log "jvm.config already points at $NewJavaHome - nothing to change."
    exit 0
}

$Backup = "$JvmConfig.bak.$(Get-Date -Format 'yyyyMMddHHmmss')"
Copy-Item -LiteralPath $JvmConfig -Destination $Backup
Log "Backed up jvm.config to $Backup"

$utf8NoBom = New-Object Text.UTF8Encoding($false)
if ($m.Success) {
    $oldLine = $m.Value.TrimEnd("`r")
    # Replace only the java.home part, keeping the line's own ending
    $text = $text.Substring(0, $m.Index) + $NewLine + $(if ($m.Value.EndsWith("`r")) { "`r" } else { '' }) +
            $text.Substring($m.Index + $m.Length)
    [IO.File]::WriteAllText($JvmConfig, $text, $utf8NoBom)
    Log "Was: $($oldLine.Trim())"
} else {
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $text = $text + $nl + $NewLine + $nl
    [IO.File]::WriteAllText($JvmConfig, $text, $utf8NoBom)
    Log 'No java.home line existed - appended one.'
}
Log "Now: $NewLine"

# ---- 5. Restart (optional) ----------------------------------------------------
$rollback = "Copy-Item -LiteralPath '$Backup' -Destination '$JvmConfig' -Force; Restart-Service -Name '$ServiceName'"
if ($Restart) {
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (-not $svc) { $svc = Get-Service -DisplayName $ServiceName -ErrorAction SilentlyContinue }
    if (-not $svc) {
        $cands = (Get-Service -DisplayName 'ColdFusion 2023*' -ErrorAction SilentlyContinue | ForEach-Object { $_.DisplayName }) -join ', '
        Die "Service '$ServiceName' not found. ColdFusion services here: $cands. Pass -ServiceName."
    }
    Log "Restarting $($svc.DisplayName)"
    try { Restart-Service -InputObject $svc -Force }
    catch { Die "Restart failed. Roll back: $rollback" }
} else {
    Log "Done. Restart ColdFusion to load the new JVM:  Restart-Service -Name '$ServiceName'"
}
Log "Rollback: $rollback"
