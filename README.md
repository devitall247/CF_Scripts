# CF_Scripts

Admin scripts for ColdFusion servers.

## cf2023-update-java.sh

Downloads Adobe's JDK RPM, installs it, and points ColdFusion 2023's `jvm.config` at it (RHEL 9).

```bash
sudo ./cf2023-update-java.sh                  # install via dnf, update cfusion's jvm.config
sudo RESTART_CF=yes ./cf2023-update-java.sh   # ...and restart ColdFusion
sudo INSTALL_MODE=extract JAVA_HOME_DIR=/opt/java/jdk-17.0.21.1 ./cf2023-update-java.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `JAVA_VERSION` | `17.0.21.1` | Version expected from `java -version` |
| `JAVA_URL` | Adobe cfdownload link for that version | RPM to download |
| `JAVA_SHA256` | (empty) | Optional checksum of the RPM |
| `DOWNLOAD_DIR` | `/opt/installers/java` | Where the RPM is kept |
| `INSTALL_MODE` | `rpm` | `rpm` = `dnf install` (also becomes the system `java`); `extract` = unpack only |
| `JAVA_HOME_DIR` | `/opt/java/jdk-$JAVA_VERSION` | Install folder for `extract` mode |
| `CF_HOME` | `/opt/coldfusion2023` | ColdFusion 2023 root |
| `CF_INSTANCE` | `cfusion` | Instance to update; run once per instance |
| `RESTART_CF` | `no` | `yes` runs `bin/coldfusion restart` |

`jvm.config` is backed up to `jvm.config.bak.<timestamp>` before it is changed; the script prints the rollback command.

## cf2023-update-java.ps1

Windows version of the script above. It downloads Adobe's Windows JDK zip, unpacks it and points ColdFusion 2023's `jvm.config` at it. Run it from an elevated prompt. It works on Windows PowerShell 5.1 and PowerShell 7.

```powershell
.\cf2023-update-java.ps1                                  # unpack to C:\Java\jdk-17.0.21.1, update cfusion's jvm.config
.\cf2023-update-java.ps1 -CFHome T:\ColdFusion2023 -Restart
.\cf2023-update-java.ps1 -CFInstance instance2 -ServiceName "ColdFusion 2023 Application Server instance2"
```

| Parameter | Default | Meaning |
|---|---|---|
| `-JavaVersion` | `17.0.21.1` | Version expected from `java -version` |
| `-JavaUrl` | Adobe cfdownload link to the `_windows-x64_bin.zip` for that version | Zip to download |
| `-JavaSha256` | (empty) | Optional checksum of the zip |
| `-DownloadDir` | `C:\Installers\Java` | Where the zip is kept |
| `-JavaHomeDir` | `C:\Java\jdk-<version>` | Install folder |
| `-CFHome` | `C:\ColdFusion2023` | ColdFusion 2023 root |
| `-CFInstance` | `cfusion` | Instance to update; run once per instance |
| `-ServiceName` | `ColdFusion 2023 Application Server` (plus ` <instance>` for other instances) | Service that `-Restart` restarts (name or display name) |
| `-Restart` | off | Restart the service when done |

`java.home` is written with forward slashes (`C:/Java/jdk-17.0.21.1`), since a single backslash is an escape in `jvm.config`. The file is backed up to `jvm.config.bak.<timestamp>` first, and the script prints the rollback command.

## cf2023-apply-update.ps1

Installs a ColdFusion 2023 update on Windows. By default it installs Update 27 (`hotfix-027-331060.jar`, released 8 December 2026) on a server that is already at Update 24 or later. Updates are cumulative, so 24, 25 and 26 all go straight to 27. It can install online or from Adobe's offline packages zip. Before installing, it backs up the whole ColdFusion folder and writes a rollback script. Run it from an elevated prompt.

```powershell
.\cf2023-apply-update.ps1 -WhatIf                     # installed level, backup size, planned steps; changes nothing
.\cf2023-apply-update.ps1 -Latest                     # newest CF2023 update listed in Adobe's feed, whatever its number
.\cf2023-apply-update.ps1                             # online install on C:\ColdFusion2023
.\cf2023-apply-update.ps1 -Offline -PackagesZip D:\Media\hotfix-packages-cf2023-027-331060.zip -BackupDir E:\CFBackups\pre-u27
```

From Command Prompt:

```bat
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\cf2023-apply-update.ps1" -Offline -PackagesZip D:\Media\hotfix-packages-cf2023-027-331060.zip
```

What it does:

1. Reads the installed level from the `cfusion\hf-updates\hf-2023-000NN-<build>` folders. It stops if the level is below 24, and exits without changes if it is already at the target level or higher. It never installs an older update over a newer one.
   - **Java:** checks that every instance's JVM (`java.home` in its `jvm.config`) is at least 17.0.21.1. If one isn't, the script asks whether to run [cf2023-update-java.ps1](cf2023-update-java.ps1) for those instances, then checks again. If you answer no, it stops without changing anything.
   - **AWS:** on Amazon EC2, or with `-Ami`, it warns that an install from Adobe's AWS AMI will probably need `cfusion-req.jar` replaced after the update. It lists where that jar is and asks whether to continue.
2. Gets the installer and checks it against Adobe's MD5:
   - **Online:** downloads `hotfix-027-331060.jar`.
   - **`-Offline`:** uses `hotfix-packages-cf2023-027-331060.zip` (1.3 GB; MD5 `6c35006c78d7d36e57955f1c98dbda20`). Copy it to the server and pass `-PackagesZip`; if you don't, the script tries to download it. The zip is unpacked to `-PackagesDir`, and the installer jar inside it (`updateinstallers\`) is used. Every instance's `lib\neo_updates.xml` gets `<packagesurl>` set to the `file:///` URL of the unpacked `bundlesdependency.json`, as Adobe's offline steps say.
3. Stops the running `ColdFusion 2023*` services, so nothing changes during the backup.
4. Backs up the ColdFusion root to `<BackupDir>\files` with robocopy (see Backup and rollback below).
5. Runs `java -jar <jar> -i silent -f silent-27.properties` with the JVM named in `jvm.config`. It then starts the services it stopped, including when an earlier step failed.
6. Checks that `hf-updates\hf-2023-00027-331060` exists and that the install log shows no fatal errors. It also writes `changed-files.csv`, which lists every file the update added, changed or removed.

### Backup and rollback

The update writes only inside the ColdFusion root: `cfusion\` and any other instances, `wwwroot\`, `config\`, `bundles\`, and `lib\updates\`. The script backs up that whole folder while ColdFusion is stopped. Only each instance's `logs` folder and any `-BackupExclude` folders are left out. Before copying it checks there is enough free space, and afterwards it checks that the copy has the same number of files and bytes as the source. If the backup fails, nothing is installed and the services are started again.

`<BackupDir>` contains:

| File | Contents |
|---|---|
| `files\` | Copy of the ColdFusion root before the update, including the original `neo_updates.xml` and `jvm.config` |
| `manifest-before.csv` | Every file backed up: path, size, modified time |
| `changed-files.csv` | Every file the update added, changed or removed |
| `robocopy-backup.log` | The backup copy log |
| `rollback.ps1` | Restores the backup |

To roll back, run this from an elevated prompt:

```powershell
E:\CFBackups\pre-u27\rollback.ps1          # asks for confirmation; -Confirm:$false skips it
```

The rollback stops all `ColdFusion 2023*` services, mirrors `files\` back over the ColdFusion root and starts the services again. Files the update added are deleted, and the excluded `logs` folders are left alone. Adobe's own uninstall also works: Administrator > Server Update > Updates > Installed Updates > Uninstall. Note that Adobe's uninstall doesn't roll packages back, but `rollback.ps1` does.

The backup is about the size of the ColdFusion folder, and the script reports that size under `-WhatIf`. Put it on another drive with `-BackupDir`. It must be outside the ColdFusion folder. Large site folders under `wwwroot` that the update doesn't touch can be left out with `-BackupExclude 'cfusion\wwwroot\bigsite'`. They are then also left alone by the rollback.

### Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `-Latest` | off | Read the target update's level, build, jar MD5 and download link from Adobe's feed. Can't be combined with the four parameters below |
| `-FeedUrl` | `https://cfdownload.adobe.com/pub/adobe/coldfusion/xml/updates.xml` | Feed used by `-Latest` |
| `-FeedFile` | (none) | Saved copy of the feed for `-Latest`, e.g. `updateinstallers\updates.xml` from a packages zip |
| `-UpdateLevel` / `-BuildNumber` / `-UpdateMd5` | `27` / `331060` / Adobe's MD5 | Update to install. For a level other than 27, pass all three, or use `-Latest` |
| `-UpdateUrl` | Built from level and build | Jar to download (online) |
| `-MinimumLevel` | `24` | Refuse to run below this level |
| `-CFHome` | `C:\ColdFusion2023` | ColdFusion 2023 root |
| `-DownloadDir` | `C:\Installers\ColdFusion` | Downloads, unpacked packages, silent properties file, default backup location |
| `-JavaExe` | `java.home` from `cfusion\bin\jvm.config` | JVM that runs the installer |
| `-Offline` | off | Install from the packages zip |
| `-PackagesZip` | `<DownloadDir>\hotfix-packages-cf2023-027-331060.zip` | Packages zip (downloaded if missing) |
| `-PackagesMd5` / `-PackagesZipUrl` | Adobe's values for Update 27 | Packages zip checksum and download link. For a later update, take these from Adobe's tech note |
| `-PackagesDir` | `<DownloadDir>\cf2023-packages-027-331060` | Where the zip is unpacked. Keep it after installing |
| `-PackagesUrl` | `file:///` URL of `<PackagesDir>\bundlesdependency.json` | Value written to `<packagesurl>` |
| `-RestorePackagesUrl` | off | Put the original `<packagesurl>` back after a successful install |
| `-BackupDir` | `<DownloadDir>\backup-u27-<timestamp>` | Backup and rollback folder |
| `-BackupExclude` | (none) | Extra folders under `-CFHome` to leave out of backup and rollback |
| `-SkipBackup` | off | No backup and no `rollback.ps1`. Not recommended |
| `-NoServiceControl` | off | Don't stop or start services (the backup then runs with ColdFusion up) |
| `-MinimumJavaVersion` | `17.0.21.1` | Lowest JVM version accepted for every instance |
| `-JavaUpdateScript` | `cf2023-update-java.ps1` next to this script | Script offered when Java is too old |
| `-SkipJavaCheck` | off | Don't check Java |
| `-Ami` | off | Give the AWS AMI `cfusion-req.jar` warning even when EC2 isn't detected |
| `-Yes` | off | Answer yes to the prompts: run the Java update, continue on EC2. Without it, a run with no one to answer (scheduled task, `-NonInteractive`) takes no and stops |
| `-Force` | off | Install even if below `-MinimumLevel` or the level can't be read |

Notes:

- **Online installs** download updated packages from Adobe during the install, so the server needs outbound HTTPS.
- **`<packagesurl>` format:** Adobe doesn't document the format of this value. The script writes a `file:///` URL. If the Package Manager can't read it, rerun with `-PackagesUrl` set to a plain path. You can also serve `-PackagesDir` from a local web server and pass its `http://` URL to `bundlesdependency.json`.
- **After an offline install,** `<packagesurl>` keeps pointing at `-PackagesDir` unless you pass `-RestorePackagesUrl`. If any package didn't update, fix it with `cfusion\bin\cfpm.bat`.

### Java and AWS checks

**Java.** The Java update script changes `jvm.config` before the backup is taken, so `rollback.ps1` keeps the new Java. To go back to the old Java as well, use the `jvm.config.bak.<timestamp>` rollback that the Java script prints. The JDK itself is installed outside the ColdFusion folder.

**AWS.** The script detects EC2 locally, from the manufacturer, UUID and BIOS that Windows reports, without any network call. It can't tell whether ColdFusion came from Adobe's Marketplace AMI or was installed on EC2 with your own license, so it asks. After the install it reports:

- whether the update changed `cfusion-req.jar`
- where the original copy is in the backup
- a reminder to replace the jar and check the license in the Administrator

### -Latest

`-Latest` reads Adobe's update feed (the same one the ColdFusion Administrator checks) and installs the highest-numbered CF2023 update listed. When Update 28 comes out, `-Latest` picks it up with no script change. Without `-Latest`, the script installs Update 27.

- **Feed address:** the script reads the feed from `cfdownload.adobe.com`, where `https://www.adobe.com/go/coldfusion-updates` redirects. `www.adobe.com` itself refuses requests from PowerShell (HTTP 403).
- **What it checks:** the feed entry's id must match its level and build, and the download link must be on `cfdownload.adobe.com`. The downloaded jar is checked against the feed's MD5.
- **`-Latest -Offline`:** the feed doesn't include the packages zip MD5. Pass `-PackagesMd5` from the update's tech note. Without it, the script checks only the installer jar inside the zip, against the feed MD5. A server with no internet access can use `-FeedFile` with the `updates.xml` from the packages zip.
- **End of a run:** the script lists Adobe's notes for every update between the old and new level. For updates after 27, which this script hasn't reviewed, it gives the tech note link instead.

Before going from 24 to 27, read the notes for Updates 25, 26 and 27. Changes that can break existing apps:

- **25:** `xmlParse` rejects DOCTYPE by default.
- **26:** an outbound network policy blocks private and metadata addresses, `__CFTEXT__`-style form fields can no longer overwrite other fields, and sandbox checks are tighter.
- **27:** Allowed SQL validation can reject T-SQL batches. Also, the blocked upload extensions need **Restore Default Extensions** in the Administrator.

## cf-convert-to-utf8.ps1

Finds `.cfm`, `.cfc`, `.cfml`, `.htm` and `.html` files saved as windows-1252 (Latin-1) and converts them to UTF-8. Use it when ColdFusion runs with `-Dfile.encoding=UTF-8`: ColdFusion then reads files without a BOM or `cfprocessingdirective` as UTF-8, so Latin-1 files show accented letters as �. Runs on Windows PowerShell 5.1 and PowerShell 7.

```powershell
.\cf-convert-to-utf8.ps1 -Path T:\sites\census01                       # report only, changes nothing
.\cf-convert-to-utf8.ps1 -Path T:\sites\census01 -Apply -FixDirectives  # convert
```

| Status | Meaning | With `-Apply` |
|---|---|---|
| `ascii`, `utf8`, `utf8-bom` | Already fine | Left alone |
| `legacy` | Not valid UTF-8; read as windows-1252 | Converted to UTF-8, no BOM |
| `mixed` | Both UTF-8 sequences and invalid bytes | Left alone: fix by hand |
| `check-directive` | UTF-8 file that declares a Latin-1 `pageencoding` | Left alone: fix the directive by hand |

| Parameter | Default | Meaning |
|---|---|---|
| `-Path` | (required) | Folder to scan, including subfolders |
| `-Apply` | off | Convert; without it the script only reports |
| `-FixDirectives` | off | In converted files, change Latin-1 `cfprocessingdirective pageencoding` and `<meta charset>` values to `utf-8` |
| `-BackupDir` | `<folder>-encoding-backup-<timestamp>`, next to `-Path` | Where originals of converted files are copied, keeping their relative paths |
| `-ReportPath` | (none) | Save the full report as CSV |
| `-Include` | `*.cfm, *.cfc, *.cfml, *.htm, *.html` | File patterns to scan |
| `-SourceCodePage` | `1252` | Encoding assumed for `legacy` files |

`<cfcontent charset=...>` is reported but not changed: it sets the output encoding, which still works after conversion. Running the script again converts nothing new. After converting, stop ColdFusion, clear `cfusion\wwwroot\WEB-INF\cfclasses` and start it again, or ColdFusion may keep serving the old compiled pages.

## Testing

Requires Docker.

`test/run-tests.sh` runs `cf2023-update-java.sh` in a RHEL 9 UBI x86_64 container against a mock ColdFusion 2023 layout (no real ColdFusion). The RPM is cached in `test/.rpm-cache/` (git-ignored) so later runs skip the download.

```bash
test/run-tests.sh
```

`test/run-convert-tests.sh` runs `cf-convert-to-utf8.ps1` with PowerShell 7 (from the .NET SDK image) against sample files written byte by byte.

```bash
test/run-convert-tests.sh
```
