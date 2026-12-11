<#
.SYNOPSIS
    Installs a ColdFusion 2023 update (default: Update 27) on a server that is already at
    Update 24 or later, online or from Adobe's offline packages zip, with a full backup and a
    generated rollback script.

.DESCRIPTION
    Updates are cumulative: Update 27 goes straight on top of 24, 25 or 26. Adobe says to read
    the notes for every update you skip; going from 24 to 27, check the Update 25 and 26 notes too.

    1. Reads the installed update level from <CFHome>\cfusion\hf-updates. Stops if it is below
       -MinimumLevel (24), and exits without changing anything if it is already at -UpdateLevel.
       Checks every instance's JVM (java.home in its jvm.config) is at least -MinimumJavaVersion
       (17.0.21.1). If not, asks to run cf2023-update-java.ps1 for those instances, and stops
       if you say no.
       On Amazon EC2 (or with -Ami), warns that an AWS AMI install will probably need
       cfusion-req.jar replaced after the update, and asks whether to continue.
    2. Gets the installer and checks MD5s against Adobe's published values:
         online  (default)  downloads hotfix-027-331060.jar.
         -Offline           uses Adobe's packages zip (hotfix-packages-cf2023-027-331060.zip, about
                            1.3 GB): copy it to the server and pass -PackagesZip, or let the script
                            download it. It is unpacked to -PackagesDir and the installer jar inside
                            it is used. Every instance's lib\neo_updates.xml gets <packagesurl>
                            pointed at the unpacked bundlesdependency.json, as Adobe's offline steps say.
    3. Stops the running ColdFusion 2023 services so nothing changes during the backup.
    4. Backs up the whole ColdFusion root (everything the update and this script can change:
       cfusion, other instances, wwwroot, config, bundles, neo_updates.xml) with robocopy, except
       each instance's logs folder and any -BackupExclude folders. Checks free space first and
       checks the copy's file count and size afterwards. Writes rollback.ps1 next to the backup.
    5. Runs the installer silently with the JVM named in jvm.config, then starts the services
       it stopped (also if anything fails after they were stopped).
    6. Checks the update's hf-updates folder and install log, and writes changed-files.csv:
       every file added, changed or removed, compared with the pre-install list.

    Rollback: run <BackupDir>\rollback.ps1 from an elevated prompt. It stops ColdFusion, mirrors
    the backup back over the ColdFusion root (files the update added are deleted; the excluded
    logs folders are left alone), and starts the services again.
    Adobe's own uninstall (Administrator > Server Update > Updates > Installed Updates) also works.

    Runs on Windows PowerShell 5.1 and PowerShell 7. Run from an elevated prompt.

.EXAMPLE
    .\cf2023-apply-update.ps1 -WhatIf
    Show the installed level, backup size and planned steps; changes nothing.

.EXAMPLE
    .\cf2023-apply-update.ps1
    Online install of Update 27 on C:\ColdFusion2023, backup under C:\Installers\ColdFusion.

.EXAMPLE
    .\cf2023-apply-update.ps1 -Latest
    Install the newest CF2023 update in Adobe's feed (Update 28 once it exists), with level,
    build, MD5 and download link taken from the feed.

.EXAMPLE
    .\cf2023-apply-update.ps1 -Offline -PackagesZip D:\Media\hotfix-packages-cf2023-027-331060.zip -BackupDir E:\CFBackups\pre-u27
    Install from the packages zip on a server with no internet access, backup on another drive.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [int]$UpdateLevel = 27,
    [string]$BuildNumber = '331060',
    [string]$UpdateMd5 = 'dd98da46551d02872d2ddf8f6cb06434',     # hotfix jar, from https://www.adobe.com/go/coldfusion-updates
    [string]$UpdateUrl,                                          # default built from level and build
    [switch]$Latest,                                             # take level, build, MD5 and URL of the newest CF2023 update from Adobe's feed
    # Where www.adobe.com/go/coldfusion-updates redirects; www.adobe.com refuses PowerShell's requests (403)
    [string]$FeedUrl = 'https://cfdownload.adobe.com/pub/adobe/coldfusion/xml/updates.xml',
    [string]$FeedFile,                                           # saved copy of the feed (e.g. updateinstallers\updates.xml from a packages zip)
    [int]$MinimumLevel = 24,
    [string]$CFHome = 'C:\ColdFusion2023',
    [string]$DownloadDir = 'C:\Installers\ColdFusion',
    [string]$JavaExe,                                            # default: java.home from cfusion's jvm.config

    # Offline packages
    [switch]$Offline,
    [string]$PackagesZip,                                        # default <DownloadDir>\hotfix-packages-cf2023-<level>-<build>.zip
    [string]$PackagesMd5 = '6c35006c78d7d36e57955f1c98dbda20',   # packages zip, from Adobe's Update 27 tech note
    [string]$PackagesZipUrl,                                     # default built from level and build
    [string]$PackagesDir,                                        # default <DownloadDir>\cf2023-packages-<level>-<build>
    [string]$PackagesUrl,                                        # default file:/// URL of <PackagesDir>\bundlesdependency.json
    [switch]$RestorePackagesUrl,                                 # put the original <packagesurl> back after a good install

    # Backup
    [string]$BackupDir,                                          # default <DownloadDir>\backup-u<level>-<timestamp>
    [string[]]$BackupExclude = @(),                              # extra folders under CFHome to leave out, e.g. 'cfusion\wwwroot\bigsite'
    [switch]$SkipBackup,                                         # not recommended: no rollback.ps1 is written

    # Java
    [string]$MinimumJavaVersion = '17.0.21.1',                   # every instance's JVM must be at least this
    [string]$JavaUpdateScript,                                   # default cf2023-update-java.ps1 next to this script
    [switch]$SkipJavaCheck,

    # AWS
    [switch]$Ami,                                                # treat as Adobe's AWS AMI even if EC2 isn't detected

    [switch]$Yes,                                                # answer yes to the prompts (run the Java update, continue on EC2)
    [switch]$NoServiceControl,                                   # don't stop/start services (backup then runs with CF up)
    [switch]$Force                                               # install even if below -MinimumLevel or level unknown
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Log([string]$Message) { Write-Host ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) }
function Die([string]$Message) { Log "ERROR: $Message"; exit 1 }

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Get-LatestUpdate([string]$Text) {
    # Newest ColdFusion 2023 entry in Adobe's update RSS feed
    $xml = New-Object Xml.XmlDocument
    $xml.LoadXml($Text.TrimStart([char]0xFEFF))
    $best = $null
    foreach ($item in $xml.SelectNodes('//item[starts-with(normalize-space(cfhf_id), "hf-2023-")]')) {
        $level = [int]$item.SelectSingleNode('cfhf_updatelevel').InnerText.Trim()
        if ($best -and $level -le $best.Level) { continue }
        $server = $item.SelectSingleNode('cfhf_servers/cfhf_server')
        $best = [pscustomobject]@{
            Level    = $level
            Build    = $item.SelectSingleNode('cfhf_buildnumber').InnerText.Trim()
            Id       = $item.SelectSingleNode('cfhf_id').InnerText.Trim()
            Url      = $server.SelectSingleNode('cfhf_downloadlink').InnerText.Trim()
            Md5      = $server.SelectSingleNode('cfhf_checksum').InnerText.Trim().ToLowerInvariant()
            Title    = $item.SelectSingleNode('title').InnerText.Trim()
            TechNote = $item.SelectSingleNode('cfhf_technotelink').InnerText.Trim()
        }
    }
    return $best
}

$customPackagesMd5 = $PSBoundParameters.ContainsKey('PackagesMd5')
if ($Latest) {
    foreach ($p in 'UpdateLevel', 'BuildNumber', 'UpdateMd5', 'UpdateUrl') {
        if ($PSBoundParameters.ContainsKey($p)) { Die "-Latest sets -$p from Adobe's feed; don't pass both." }
    }
    try {
        if ($FeedFile) { Log "Reading update feed: $FeedFile"; $feedText = [IO.File]::ReadAllText($FeedFile) }
        else {
            Log "Reading update feed: $FeedUrl"
            $resp = Invoke-WebRequest -Uri $FeedUrl -UseBasicParsing -TimeoutSec 60
            # .Content is a string for text/xml, bytes for some other content types
            $feedText = if ($resp.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }
        }
        $newest = Get-LatestUpdate $feedText
    } catch { Die "Couldn't read Adobe's update feed: $($_.Exception.Message). Pass -FeedFile, or leave out -Latest." }
    if (-not $newest) { Die 'No ColdFusion 2023 updates found in the feed.' }
    if ($newest.Id -ne ('hf-2023-{0:D5}-{1}' -f $newest.Level, $newest.Build)) { Die "Feed entry looks malformed: id $($newest.Id), level $($newest.Level), build $($newest.Build)." }
    if ($newest.Url -notmatch '^https://cfdownload\.adobe\.com/') { Die "Feed download link isn't on cfdownload.adobe.com: $($newest.Url)" }
    $UpdateLevel = $newest.Level; $BuildNumber = $newest.Build; $UpdateMd5 = $newest.Md5; $UpdateUrl = $newest.Url
    Log "Newest in feed: $($newest.Title) ($($newest.Id)), tech note $($newest.TechNote)"
} elseif ($UpdateLevel -ne 27 -and -not ($PSBoundParameters.ContainsKey('BuildNumber') -and $PSBoundParameters.ContainsKey('UpdateMd5'))) {
    Die "For Update $UpdateLevel pass -BuildNumber and -UpdateMd5 too (from https://www.adobe.com/go/coldfusion-updates), or use -Latest."
}
# The built-in packages MD5 belongs to Update 27; for any other update the zip can't be checked
# (the installer jar inside it is still checked against the feed MD5)
if ($Offline -and -not $customPackagesMd5 -and $UpdateLevel -ne 27) {
    Log "WARNING: no packages zip MD5 for Update $UpdateLevel - the zip won't be checked. Pass -PackagesMd5 from Adobe's tech note to check it."
    $PackagesMd5 = ''
}

$hfName  ='hotfix-{0:D3}-{1}.jar' -f $UpdateLevel, $BuildNumber
$hfId    = 'hf-2023-{0:D5}-{1}' -f $UpdateLevel, $BuildNumber
$pkgName = 'hotfix-packages-cf2023-{0:D3}-{1}.zip' -f $UpdateLevel, $BuildNumber
$stamp   = Get-Date -Format 'yyyyMMddHHmmss'
if (-not $UpdateUrl)      { $UpdateUrl      = "https://cfdownload.adobe.com/pub/adobe/coldfusion/2023/updates/$hfName" }
if (-not $PackagesZipUrl) { $PackagesZipUrl = "https://cfdownload.adobe.com/pub/adobe/coldfusion/2023/packages/$pkgName" }
if (-not $PackagesZip)    { $PackagesZip    = Join-Path $DownloadDir $pkgName }
if (-not $PackagesDir)    { $PackagesDir    = Join-Path $DownloadDir ('cf2023-packages-{0:D3}-{1}' -f $UpdateLevel, $BuildNumber) }
if (-not $BackupDir)      { $BackupDir      = Join-Path $DownloadDir "backup-u$UpdateLevel-$stamp" }

$CFHome  = $CFHome.TrimEnd('\')
$HfDir   = Join-Path $CFHome 'cfusion\hf-updates'
$JvmCfg  = Join-Path $CFHome 'cfusion\bin\jvm.config'


function Get-UpdateLevel {
    # One folder per installed update: hf-2023-000NN-<build>
    if (-not (Test-Path -LiteralPath $HfDir)) { return $null }
    $levels = Get-ChildItem -LiteralPath $HfDir -Directory |
              Where-Object { $_.Name -match '^hf-2023-(\d{5})-\d+$' } |
              ForEach-Object { [int]$Matches[1] }
    if (-not $levels) { return 0 }
    return ($levels | Measure-Object -Maximum).Maximum
}

function Get-CFJava([string]$Config = $JvmCfg) {
    $text = [IO.File]::ReadAllText($Config)
    $m = [regex]::Match($text, '(?m)^[ \t]*java\.home[ \t]*=[ \t]*(.*?)[ \t]*\r?$')
    if (-not $m.Success) { return $null }
    # jvm.config is properties-style: \\ means \ ; relative paths are relative to the instance's bin
    $jh = $m.Groups[1].Value -replace '\\\\', '\' -replace '/', '\'
    if (-not [IO.Path]::IsPathRooted($jh)) { $jh = Join-Path (Split-Path -Parent $Config) $jh }
    return Join-Path $jh 'bin\java.exe'
}

function ConvertTo-JavaVersion([string]$Text) {
    # 'java -version' output -> [version]; '17.0.21.1' / '17.0.21' / '17.0.21+9' / '1.8.0_402' all handled
    $m = [regex]::Match($Text, 'version "([^"]+)"')
    if (-not $m.Success) { return $null }
    $parts = @(($m.Groups[1].Value -split '[+\-]')[0] -split '[._]' | Where-Object { $_ -match '^\d+$' } | Select-Object -First 4)
    if ($parts.Count -eq 0) { return $null }
    while ($parts.Count -lt 4) { $parts += '0' }
    return [version]($parts -join '.')
}

function Get-JavaVersion([string]$Exe) {
    # java -version writes to stderr; go through cmd so PowerShell 5.1 doesn't treat it as an error
    $out = (& cmd.exe /c "`"$Exe`" -version 2>&1") -join "`n"
    return ConvertTo-JavaVersion $out
}

function Confirm-Step([string]$Question) {
    # $true with -Yes; asks when a person is at the console; $false when nobody can answer
    if ($Yes) { Log "$Question -> yes (-Yes)"; return $true }
    if (-not [Environment]::UserInteractive -or $Host.Name -notmatch 'ConsoleHost|Visual Studio Code Host') {
        Log "$Question -> no (no one to ask; pass -Yes to answer yes)"; return $false
    }
    $choices = [Management.Automation.Host.ChoiceDescription[]]@('&Yes', '&No')
    try { return $Host.UI.PromptForChoice('', $Question, $choices, 1) -eq 0 }
    catch { Log "$Question -> no (can't prompt: started with -NonInteractive? pass -Yes to answer yes)"; return $false }
}

function Test-Ec2 {
    # Local checks only (no network): EC2 sets the manufacturer, UUID or BIOS version to Amazon/EC2
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        if ($cs.Manufacturer -match 'Amazon') { return $true }
        $prod = Get-CimInstance Win32_ComputerSystemProduct -ErrorAction Stop
        if ($prod.UUID -match '^EC2') { return $true }
        $bios = Get-CimInstance Win32_BIOS -ErrorAction Stop
        if ("$($bios.Version) $($bios.SMBIOSBIOSVersion) $($bios.Manufacturer)" -match 'amazon') { return $true }
    } catch { }
    return $false
}

function Get-FileMd5([string]$File) { (Get-FileHash -LiteralPath $File -Algorithm MD5).Hash.ToLowerInvariant() }

function Test-Md5([string]$File, [string]$Expected) {
    if (-not $Expected) { return $true }
    return (Get-FileMd5 $File) -eq $Expected.ToLowerInvariant()
}

function Get-Download([string]$Url, [string]$File, [string]$Md5) {
    # Keeps a file already there if its MD5 matches; otherwise downloads (3 tries) and checks.
    if ((Test-Path -LiteralPath $File) -and (Test-Md5 $File $Md5)) { Log "Already downloaded: $File"; return }
    if (-not $PSCmdlet.ShouldProcess($File, "Download $Url")) { return }
    Log "Downloading $Url"
    $part = "$File.part"
    $done = $false
    for ($i = 1; $i -le 3 -and -not $done; $i++) {
        try { Invoke-WebRequest -Uri $Url -OutFile $part -UseBasicParsing -TimeoutSec 3600; $done = $true }
        catch { Log "Attempt $i failed: $($_.Exception.Message)"; Start-Sleep -Seconds 5 }
    }
    if (-not $done) { Remove-Item -LiteralPath $part -ErrorAction SilentlyContinue; Die "Download failed: $Url" }
    Move-Item -LiteralPath $part -Destination $File -Force
    if (-not (Test-Md5 $File $Md5)) { Die "MD5 mismatch for $File (expected $Md5). Delete it and run again." }
    Log "MD5 verified: $File"
}

function Test-Excluded([string]$FullName, [string[]]$ExcludeFull) {
    foreach ($x in $ExcludeFull) {
        if ($FullName.Equals($x, 'OrdinalIgnoreCase') -or $FullName.StartsWith($x + '\', 'OrdinalIgnoreCase')) { return $true }
    }
    return $false
}

function Get-Manifest([string]$Root, [string[]]$ExcludeFull) {
    # Relative path, size and last-write time of every file under Root, minus excluded folders
    $prefix = $Root.TrimEnd('\').Length + 1
    Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { -not (Test-Excluded $_.FullName $ExcludeFull) } |
        ForEach-Object {
            [pscustomobject]@{
                Path     = $_.FullName.Substring($prefix)
                Length   = $_.Length
                Modified = $_.LastWriteTimeUtc.ToString('o')
            }
        }
}

function Set-PackagesUrl([string]$File, [string]$Value) {
    # <packagesurl> element in neo_updates.xml (attribute form handled too); returns the old value
    $doc = New-Object Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($File)
    $old = $null
    $node = $doc.SelectSingleNode('//packagesurl')
    if ($node) {
        $old = $node.InnerText; $node.InnerText = $Value
    } else {
        $upd = $doc.SelectSingleNode('//update')
        if ($upd -and $upd.Attributes['packagesurl']) {
            $old = $upd.GetAttribute('packagesurl'); $upd.SetAttribute('packagesurl', $Value)
        } else {
            $parent = if ($upd) { $upd } else { $doc.DocumentElement }
            $node = $doc.CreateElement('packagesurl'); $node.InnerText = $Value
            [void]$parent.AppendChild($node)
        }
    }
    $settings = New-Object Xml.XmlWriterSettings
    $settings.Encoding = New-Object Text.UTF8Encoding($false)
    $settings.OmitXmlDeclaration = -not ($doc.FirstChild -is [Xml.XmlDeclaration])
    $w = [Xml.XmlWriter]::Create($File, $settings)
    try { $doc.Save($w) } finally { $w.Close() }
    return $old
}

# ---- Preflight ----------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Die 'Run from an elevated (Administrator) PowerShell prompt.'
}
if (-not (Test-Path -LiteralPath $JvmCfg -PathType Leaf)) { Die "ColdFusion 2023 not found: no $JvmCfg (check -CFHome)." }

$current = Get-UpdateLevel
if ($null -eq $current) {
    if (-not $Force) { Die "No $HfDir folder, so the installed update level is unknown. Check -CFHome, or pass -Force." }
    Log 'WARNING: installed update level unknown - continuing because of -Force.'
} else {
    Log "Installed: ColdFusion 2023 Update $current. Target: Update $UpdateLevel ($hfId)."
    if ($current -ge $UpdateLevel) { Log "Already at Update $current - nothing to do."; exit 0 }
    if ($current -lt $MinimumLevel) {
        if (-not $Force) { Die "Installed level $current is below the minimum $MinimumLevel. Pass -Force to install anyway." }
        Log "WARNING: below minimum level $MinimumLevel - continuing because of -Force."
    }
}

$bdir = [IO.Path]::GetFullPath($BackupDir).TrimEnd('\')
if ($bdir.Equals($CFHome, 'OrdinalIgnoreCase') -or $bdir.StartsWith($CFHome + '\', 'OrdinalIgnoreCase')) {
    Die "-BackupDir must be outside $CFHome."
}

# Instances = folders under CFHome with bin\jvm.config (cfusion plus any added instances)
$instances = @(Get-ChildItem -LiteralPath $CFHome -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'bin\jvm.config') })
Log "Instances: $(($instances | ForEach-Object Name) -join ', ')"

# ---- Java: every instance's JVM must be at least -MinimumJavaVersion ---------------
function Get-OldJavaInstances {
    $minV = [version](ConvertTo-JavaVersion "version `"$MinimumJavaVersion`"")
    $old = @()
    foreach ($inst in $instances) {
        $exe = Get-CFJava (Join-Path $inst.FullName 'bin\jvm.config')
        $v = if ($exe -and (Test-Path -LiteralPath $exe)) { Get-JavaVersion $exe } else { $null }
        $shown = if ($v) { $v.ToString() } else { 'unknown' }
        Log "Java for $($inst.Name): $shown ($exe)"
        if (-not $v -or $v -lt $minV) { $old += $inst }
    }
    return , $old
}
if ($SkipJavaCheck) {
    Log 'WARNING: Java version check skipped (-SkipJavaCheck).'
} else {
    $oldJava = Get-OldJavaInstances
    if ($oldJava.Count) {
        $names = ($oldJava | ForEach-Object Name) -join ', '
        Log "Java is older than $MinimumJavaVersion (or unreadable) for: $names"
        if (-not $JavaUpdateScript) { $JavaUpdateScript = Join-Path $PSScriptRoot 'cf2023-update-java.ps1' }
        if ($WhatIfPreference) {
            Log "WhatIf: would offer to run $JavaUpdateScript -JavaVersion $MinimumJavaVersion for: $names"
        } elseif (-not (Test-Path -LiteralPath $JavaUpdateScript)) {
            Die "Update Java to $MinimumJavaVersion first: $JavaUpdateScript not found (pass -JavaUpdateScript)."
        } elseif (Confirm-Step "Run the Java update script now to install Java $MinimumJavaVersion for $names?") {
            foreach ($inst in $oldJava) {
                Log "Running $JavaUpdateScript for $($inst.Name)"
                $global:LASTEXITCODE = 0
                & $JavaUpdateScript -JavaVersion $MinimumJavaVersion -CFHome $CFHome -CFInstance $inst.Name
                if ($LASTEXITCODE) { Die "Java update failed for $($inst.Name) (exit $LASTEXITCODE). Nothing else was changed." }
            }
            $oldJava = Get-OldJavaInstances
            if ($oldJava.Count) { Die "Java is still older than $MinimumJavaVersion for: $(($oldJava | ForEach-Object Name) -join ', ')." }
            Log "Java is now $MinimumJavaVersion or later everywhere. Its own rollback is the jvm.config.bak.* file it printed."
        } else {
            Die "Update Java first: $JavaUpdateScript -JavaVersion $MinimumJavaVersion (once per instance), then run this again."
        }
    }
}

if (-not $JavaExe) { $JavaExe = Get-CFJava }
if (-not $JavaExe -or -not (Test-Path -LiteralPath $JavaExe)) {
    Die "Couldn't find the JVM ColdFusion uses (java.home in $JvmCfg gave '$JavaExe'). Pass -JavaExe."
}
Log "Installer JVM: $JavaExe"

# ---- AWS AMI: the update can break the AMI's licensing jar -------------------------
$reqJars = @($instances | ForEach-Object { Get-ChildItem -LiteralPath (Join-Path $_.FullName 'lib') -Recurse -Filter 'cfusion-req.jar' -ErrorAction SilentlyContinue })
$onAws = $Ami -or (Test-Ec2)
if ($onAws) {
    $why = if ($Ami) { '-Ami was passed' } else { 'this server runs on Amazon EC2' }
    Log "WARNING: $why. If ColdFusion came from Adobe's AWS Marketplace AMI, cfusion-req.jar will probably need to be replaced after the update, or the AMI license may stop working."
    if ($reqJars) { $reqJars | ForEach-Object { Log "  Found: $($_.FullName)" } } else { Log '  No cfusion-req.jar found under the instances'' lib folders.' }
    Log '  Have the replacement cfusion-req.jar ready before continuing. The original is kept in the backup.'
    if (-not $WhatIfPreference -and -not (Confirm-Step 'Continue with the update?')) { Log 'Stopped - nothing was changed.'; exit 0 }
}

# Logs are skipped by backup and rollback alike; the update doesn't write there
$excludeFull = @($instances | ForEach-Object { Join-Path $_.FullName 'logs' })
foreach ($x in $BackupExclude) { $excludeFull += [IO.Path]::GetFullPath((Join-Path $CFHome $x)).TrimEnd('\') }

New-Item -ItemType Directory -Force -Path $DownloadDir -WhatIf:$false | Out-Null

# ---- 1. Installer (online jar or offline packages) -----------------------------
$neoFiles = @()
if ($Offline) {
    $depJson = Join-Path $PackagesDir 'bundlesdependency.json'
    if (Test-Path -LiteralPath $depJson) {
        Log "Packages already unpacked: $PackagesDir"
    } else {
        if (-not (Test-Path -LiteralPath $PackagesZip)) { Get-Download $PackagesZipUrl $PackagesZip $PackagesMd5 }
        elseif (-not (Test-Md5 $PackagesZip $PackagesMd5)) { Die "MD5 mismatch for $PackagesZip (expected $PackagesMd5)." }
        else { Log "MD5 verified: $PackagesZip" }
        if ($PSCmdlet.ShouldProcess($PackagesDir, "Unpack $PackagesZip")) {
            Log "Unpacking $PackagesZip to $PackagesDir (about 1.4 GB)"
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $tmp = "$PackagesDir.part"
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
            [IO.Compression.ZipFile]::ExtractToDirectory($PackagesZip, $tmp)
            # Repository root = the folder holding bundlesdependency.json (top level, or one folder down)
            $found = Get-ChildItem -LiteralPath $tmp -Filter bundlesdependency.json -Recurse -Depth 1 | Select-Object -First 1
            if (-not $found) { Die "No bundlesdependency.json in $PackagesZip - is it the packages zip?" }
            Move-Item -LiteralPath $found.DirectoryName -Destination $PackagesDir
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
        }
    }
    $JarFile = Join-Path $PackagesDir "updateinstallers\$hfName"
    if (-not $PackagesUrl) { $PackagesUrl = ([Uri](Join-Path $PackagesDir 'bundlesdependency.json')).AbsoluteUri }
    $neoFiles = @($instances | ForEach-Object { Join-Path $_.FullName 'lib\neo_updates.xml' } | Where-Object { Test-Path -LiteralPath $_ })
    Log "Offline packages URL: $PackagesUrl"
} else {
    $JarFile = Join-Path $DownloadDir $hfName
    Get-Download $UpdateUrl $JarFile $UpdateMd5
}
if ((Test-Path -LiteralPath $JarFile) -and -not (Test-Md5 $JarFile $UpdateMd5)) { Die "MD5 mismatch for $JarFile (expected $UpdateMd5)." }

# ---- Plan -------------------------------------------------------------------------
$services = @()
if (-not $NoServiceControl) {
    $services = @(Get-Service -DisplayName 'ColdFusion 2023*' -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' })
}
Log 'Measuring the ColdFusion folder...'
$before = @(Get-Manifest $CFHome $excludeFull)
$bytes  = ($before | Measure-Object Length -Sum).Sum
if (-not $bytes) { $bytes = 0 }
Log ("To back up: {0:N0} files, {1:N2} GB (excluded: {2})" -f $before.Count, ($bytes / 1GB), ($excludeFull -join ', '))
if (-not $SkipBackup) {
    $qual = [IO.Path]::GetPathRoot($bdir)
    $free = (New-Object IO.DriveInfo($qual)).AvailableFreeSpace
    Log ("Free on {0}: {1:N2} GB" -f $qual, ($free / 1GB))
    if ($free -lt ($bytes * 1.1 + 1GB)) { Die "Not enough free space on $qual for the backup. Pass -BackupDir on another drive." }
}

$plan = "Stop: $(($services | ForEach-Object DisplayName) -join ', '); " +
        $(if ($SkipBackup) { 'NO backup; ' } else { "back up to $bdir; " }) +
        $(if ($Offline) { "point packagesurl in $($neoFiles.Count) neo_updates.xml at $PackagesUrl; " } else { '' }) +
        "install $JarFile; start services again"
if (-not $PSCmdlet.ShouldProcess($CFHome, $plan)) { exit 0 }
if (-not (Test-Path -LiteralPath $JarFile)) { Die "Installer not found: $JarFile" }
if ($NoServiceControl) { Log 'WARNING: -NoServiceControl: backing up while ColdFusion may be running.' }

# ---- 2-5. Stop, back up, install, start (services restart even on failure) -------
$installOk = $false
$failure = $null
$oldPackagesUrls = @{}
try {
    foreach ($s in $services) { Log "Stopping $($s.DisplayName)"; Stop-Service -InputObject $s -Force }

    if (-not $SkipBackup) {
        $filesDir = Join-Path $bdir 'files'
        New-Item -ItemType Directory -Force -Path $filesDir | Out-Null
        $before = @(Get-Manifest $CFHome $excludeFull)          # again, now that CF is stopped
        $before | Export-Csv -LiteralPath (Join-Path $bdir 'manifest-before.csv') -NoTypeInformation -Encoding UTF8
        Log "Backing up $CFHome to $filesDir"
        $rcArgs = @($CFHome, $filesDir, '/E', '/COPY:DAT', '/DCOPY:T', '/R:2', '/W:2', '/NP', '/NFL', '/NDL',
                    "/LOG:$(Join-Path $bdir 'robocopy-backup.log')")
        if ($excludeFull) { $rcArgs += '/XD'; $rcArgs += $excludeFull }
        & robocopy.exe @rcArgs | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "robocopy backup failed (exit $LASTEXITCODE) - see $(Join-Path $bdir 'robocopy-backup.log')" }

        $copy = @(Get-ChildItem -LiteralPath $filesDir -Recurse -File -Force)
        $copyBytes = ($copy | Measure-Object Length -Sum).Sum
        if (-not $copyBytes) { $copyBytes = 0 }
        if ($copy.Count -ne $before.Count -or $copyBytes -ne (($before | Measure-Object Length -Sum).Sum + 0)) {
            throw "Backup check failed: source $($before.Count) files / $(($before | Measure-Object Length -Sum).Sum) bytes, backup $($copy.Count) / $copyBytes."
        }
        Log ("Backup verified: {0:N0} files, {1:N2} GB" -f $copy.Count, ($copyBytes / 1GB))

        # Rollback script
        $exList = ($excludeFull | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ', '
        $rollback = @'
<#
    Rolls ColdFusion back to the backup taken before installing __HFID__ on __DATE__.
    Stops all ColdFusion 2023 services, mirrors the backup over __CFHOME__ (files added since the
    backup are deleted; the excluded folders below are left as they are), then starts the
    services that were running. Run from an elevated prompt. Add -Confirm:$false to skip the prompt.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param()
$ErrorActionPreference = 'Stop'
$CFHome  = '__CFHOME__'
$Source  = '__FILES__'
$Exclude = @(__EXCLUDE__)
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Write-Error 'Run from an elevated prompt.' }
if (-not (Test-Path -LiteralPath $Source)) { Write-Error "Backup not found: $Source" }
if (-not $PSCmdlet.ShouldProcess($CFHome, "Restore from $Source (files added since the backup are deleted)")) { return }
$svcs = @(Get-Service -DisplayName 'ColdFusion 2023*' -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' })
foreach ($s in $svcs) { Write-Host "Stopping $($s.DisplayName)"; Stop-Service -InputObject $s -Force }
$log = Join-Path (Split-Path -Parent $Source) ('robocopy-rollback-' + (Get-Date -Format 'yyyyMMddHHmmss') + '.log')
$rc = @($Source, $CFHome, '/MIR', '/COPY:DAT', '/DCOPY:T', '/R:2', '/W:2', '/NP', '/NFL', '/NDL', "/LOG:$log")
if ($Exclude) { $rc += '/XD'; $rc += $Exclude }
Write-Host "Restoring $CFHome from $Source"
& robocopy.exe @rc | Out-Null
$code = $LASTEXITCODE
foreach ($s in $svcs) { Write-Host "Starting $($s.DisplayName)"; Start-Service -InputObject $s }
if ($code -ge 8) { Write-Error "robocopy failed (exit $code) - see $log" }
Write-Host "Rollback done (robocopy exit $code, log $log)."
'@
        $rollback = $rollback.Replace('__HFID__', $hfId).Replace('__DATE__', (Get-Date -Format 'yyyy-MM-dd HH:mm')).
                              Replace('__CFHOME__', ($CFHome -replace "'", "''")).Replace('__FILES__', ($filesDir -replace "'", "''")).
                              Replace('__EXCLUDE__', $exList)
        [IO.File]::WriteAllText((Join-Path $bdir 'rollback.ps1'), $rollback, (New-Object Text.UTF8Encoding($true)))
        Log "Rollback script: $(Join-Path $bdir 'rollback.ps1')"
    }

    if ($Offline) {
        foreach ($f in $neoFiles) {
            $oldPackagesUrls[$f] = Set-PackagesUrl $f $PackagesUrl
            Log "packagesurl in $f`: '$($oldPackagesUrls[$f])' -> '$PackagesUrl'"
        }
    }

    $props = Join-Path $DownloadDir "silent-$UpdateLevel.properties"
    $propText = "INSTALLER_UI=SILENT`r`nUSER_INSTALL_DIR=$($CFHome -replace '\\', '\\')`r`nDOC_ROOT=$((Join-Path $CFHome 'cfusion\wwwroot') -replace '\\', '\\')`r`n"
    [IO.File]::WriteAllText($props, $propText, (New-Object Text.ASCIIEncoding))

    Log 'Running installer (this takes several minutes)'
    # disableZip64ExtraFieldValidation: Adobe's note for running the update jar on Java 17.0.8+
    $installArgs = @('-Djdk.util.zip.disableZip64ExtraFieldValidation=true', '-jar', "`"$JarFile`"", '-i', 'silent', '-f', "`"$props`"")
    $proc = Start-Process -FilePath $JavaExe -ArgumentList $installArgs -Wait -PassThru -NoNewWindow
    Log "Installer exit code: $($proc.ExitCode)"
    $installOk = $true
} catch {
    $failure = $_.Exception.Message
} finally {
    foreach ($s in $services) {
        $s.Refresh()
        if ($s.Status -ne 'Running') {
            Log "Starting $($s.DisplayName)"
            try { Start-Service -InputObject $s } catch { Log "WARNING: couldn't start $($s.DisplayName): $($_.Exception.Message)" }
        }
    }
}
if (-not $installOk) {
    $hint = if ($SkipBackup) { '' } else { " Nothing was installed; backup in $bdir." }
    Die "$failure$hint"
}

# ---- 6. Verify and list changed files -----------------------------------------------
$rollbackHint = if ($SkipBackup) { 'Uninstall from Administrator > Server Update > Updates.' } else { "Roll back with: $(Join-Path $bdir 'rollback.ps1')" }

$after = @(Get-Manifest $CFHome $excludeFull)
$beforeMap = @{}; foreach ($r in $before) { $beforeMap[$r.Path] = $r }
$afterMap  = @{}; foreach ($r in $after)  { $afterMap[$r.Path]  = $r }
$changes = New-Object System.Collections.Generic.List[object]
foreach ($r in $after) {
    $b = $beforeMap[$r.Path]
    if (-not $b) { $changes.Add([pscustomobject]@{ Change = 'added'; Path = $r.Path; Length = $r.Length }) }
    elseif ($b.Length -ne $r.Length -or $b.Modified -ne $r.Modified) { $changes.Add([pscustomobject]@{ Change = 'changed'; Path = $r.Path; Length = $r.Length }) }
}
foreach ($r in $before) { if (-not $afterMap[$r.Path]) { $changes.Add([pscustomobject]@{ Change = 'removed'; Path = $r.Path; Length = $r.Length }) } }
$changesCsv = if ($SkipBackup) { Join-Path $DownloadDir "changed-files-u$UpdateLevel-$stamp.csv" } else { Join-Path $bdir 'changed-files.csv' }
$changes | Export-Csv -LiteralPath $changesCsv -NoTypeInformation -Encoding UTF8
$byType = $changes | Group-Object Change | ForEach-Object { "$($_.Count) $($_.Name)" }
Log "Files touched: $($byType -join ', ') - list in $changesCsv"

$levelNow = Get-UpdateLevel
if ($levelNow -ne $UpdateLevel -or -not (Test-Path -LiteralPath (Join-Path $HfDir $hfId))) {
    Die "Update $UpdateLevel doesn't show as installed (level now: $levelNow). Check the logs under $HfDir. $rollbackHint"
}
$log = Get-ChildItem -LiteralPath (Join-Path $HfDir $hfId) -Recurse -Filter '*.log' -ErrorAction SilentlyContinue |
       Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($log) {
    $summary = @(Select-String -LiteralPath $log.FullName -Pattern 'FatalErrors|NonFatalErrors|Installation:' | Select-Object -Last 3)
    $summary | ForEach-Object { Write-Host "    $($_.Line.Trim())" }
    if ($summary | Where-Object { $_.Line -match '[1-9]\d*\s+FatalErrors' }) { Die "Installer log reports fatal errors: $($log.FullName). $rollbackHint" }
    if ($summary | Where-Object { $_.Line -match 'Installation:.*error' }) { Log "WARNING: installer finished with errors - read $($log.FullName)" }
    Log "Install log: $($log.FullName)"
} else {
    Log "WARNING: no install log found under $(Join-Path $HfDir $hfId) - check the installer output."
}

if ($Offline -and $RestorePackagesUrl) {
    foreach ($f in $neoFiles) {
        if ($null -ne $oldPackagesUrls[$f]) { [void](Set-PackagesUrl $f $oldPackagesUrls[$f]); Log "packagesurl restored in $f" }
    }
} elseif ($Offline) {
    Log "packagesurl still points at $PackagesUrl - keep $PackagesDir, or rerun with -RestorePackagesUrl next time."
}

if ($onAws) {
    Log 'AWS AMI: check cfusion-req.jar now - if ColdFusion came from Adobe''s AMI it will probably need to be replaced:'
    $reqChanges = @($changes | Where-Object { $_.Path -match '(^|\\)cfusion-req\.jar$' })
    foreach ($c in $reqChanges) { Log "  The update $($c.Change) $($c.Path)" }
    foreach ($j in $reqJars) {
        $rel = $j.FullName.Substring($CFHome.Length + 1)
        if (-not ($reqChanges | Where-Object { $_.Path -eq $rel })) { Log "  Unchanged by the update: $($j.FullName)" }
        if (-not $SkipBackup) { Log "  Original copy: $(Join-Path (Join-Path $bdir 'files') $rel)" }
    }
    Log '  Replace it with the jar for this AMI, then restart ColdFusion and check the license in the Administrator.'
}

Log "ColdFusion 2023 is now at Update $levelNow."
Log $rollbackHint
Log 'Next: Administrator > Package Manager - check every package shows as updated (cfusion\bin\cfpm.bat can fix packages).'
# Notes for every update crossed (updates are cumulative, so skipped ones apply too)
$notes = @{
    25 = @('xmlParse()/xmlValidate() reject DOCTYPE by default (ALLOWDOCTYPEDECLARATION=false).')
    26 = @('Outbound network policy blocks private, link-local and metadata addresses by default.',
           '__CFTEXT__/__CFSLIDER__/__CFGRID__ form fields can no longer overwrite other fields; tighter sandbox checks.')
    27 = @('Server Settings > Settings > Blocked file extensions: Restore Default Extensions, re-add your own, save.',
           'Datasources running T-SQL batches (DECLARE/IF/SET/BEGIN/MERGE) may fail Allowed SQL validation.')
}
$from = if ($null -eq $current) { 0 } else { $current }
Log "Review the notes for every update from $($from + 1) to $UpdateLevel (https://www.adobe.com/go/cf2023_update<N>):"
foreach ($n in ($from + 1)..$UpdateLevel) {
    if ($notes.ContainsKey($n)) { foreach ($line in $notes[$n]) { Log "  - Update $n`: $line" } }
    elseif ($n -gt 27) { Log "  - Update $n`: not reviewed by this script - read https://www.adobe.com/go/cf2023_update$n" }
}
