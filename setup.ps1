# setup.ps1 - reverse engineering toolkit for Windows Server 2022
# Run in PowerShell as Administrator.
# Everything is downloaded and installed in parallel. The server reboots by itself
# at the end if that is needed. To keep it from rebooting: $env:NO_REBOOT = 1

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole("Administrators")
if (-not $admin) { Write-Warning "Run PowerShell as Administrator."; return }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = "SilentlyContinue"
$tools = "C:\Tools"
$tmp   = "$tools\_downloads"
# A C:\Tools made by someone else (or a link pointing elsewhere) could carry planted files: do not use it.
if (Test-Path $tools) {
    $owner = (Get-Acl $tools).GetOwner([Security.Principal.SecurityIdentifier]).Value
    $trusted = "S-1-5-32-544", "S-1-5-18", [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $isLink = (Get-Item $tools -Force).Attributes -band [IO.FileAttributes]::ReparsePoint
    if ($isLink -or $trusted -notcontains $owner) {
        Write-Warning "$tools is a link or was not created by an administrator. Rename it and run again."
        return
    }
}
New-Item -ItemType Directory -Force $tools | Out-Null
# A folder in C:\ is writable by ordinary users by default, and this one goes into the machine PATH and
# holds files run as administrator. So: Administrators and SYSTEM full control, Users read and run.
icacls.exe $tools /setowner "*S-1-5-32-544" /T /C /Q | Out-Null
icacls.exe $tools /inheritance:r /grant:r "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX" /Q | Out-Null
if ($LASTEXITCODE) { Write-Warning "Cannot restrict access to $tools. Stopped."; return }
# Drop any extra permissions set on things already inside, so they inherit the ones above.
if (Get-ChildItem $tools -Force) {
    icacls.exe "$tools\*" /reset /T /C /L /Q | Out-Null
    if ($LASTEXITCODE) { Write-Warning "Cannot reset access inside $tools. Stopped."; return }
}
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:RETK_TOOLS = $tools   # inherited by the background jobs
$env:RETK_TMP   = $tmp

$failed = @()
$reboot = $false
$timer  = [Diagnostics.Stopwatch]::StartNew()
Start-Transcript -Path "$tools\setup.log" -Append | Out-Null

# Real-time scanning slows down every download and unpack, so it goes off first.
try { Set-MpPreference -DisableRealtimeMonitoring $true -ErrorAction Stop } catch { }

# --- Helpers available inside every job ---
$helpers = {
    $ErrorActionPreference = "Stop"
    $ProgressPreference = "SilentlyContinue"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tools = $env:RETK_TOOLS
    $tmp   = $env:RETK_TMP

    # Downloads a file; big files are split into 8 parts fetched in parallel.
    function Get-File($url, $out, $sha256) {
        $curl = "$env:SystemRoot\System32\curl.exe"
        $common = @("-fL", "--connect-timeout", "20", "--retry", "5", "--retry-delay", "2", "--speed-limit", "1024", "--speed-time", "60")
        [long]$size = 0
        foreach ($line in (& $curl -fsIL --connect-timeout 20 $url)) {
            if ($line -match '^content-length:\s*(\d+)') { $size = [long]$Matches[1] }
        }
        $done = $false
        if ($size -gt 32MB) {
            $count = 8
            $chunk = [long][math]::Ceiling($size / $count)
            $parts = @()
            $request = @("--parallel", "--parallel-immediate", "--parallel-max", "$count")
            for ($i = 0; $i -lt $count; $i++) {
                $from = $i * $chunk
                $to = [math]::Min($from + $chunk, $size) - 1
                $parts += "$out.part$i"
                if ($i) { $request += "--next" }
                $request += $common + @("-s", "--http1.1", "-r", "$from-$to", "-o", "$out.part$i", $url)
            }
            & $curl @request
            $got = ($parts | Where-Object { Test-Path $_ } | ForEach-Object { (Get-Item $_).Length } | Measure-Object -Sum).Sum
            if ($LASTEXITCODE -eq 0 -and $got -eq $size) {
                $target = [IO.File]::Create($out)
                foreach ($part in $parts) {
                    $source = [IO.File]::OpenRead($part)
                    $source.CopyTo($target, 4MB)
                    $source.Close()
                }
                $target.Close()
                $done = $true
            }
            $parts | Where-Object { Test-Path $_ } | Remove-Item -Force
        }
        if (-not $done) {
            & $curl @common -sS -o $out $url
            if ($LASTEXITCODE) { throw "download failed: $url" }
        }
        if ($sha256 -and (Get-FileHash $out -Algorithm SHA256).Hash -ne $sha256) { throw "checksum mismatch: $url" }
    }

    function Get-Asset($repo, $pattern) {
        $release = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing
        $asset = @($release.assets | Where-Object { $_.name -match $pattern })[0]
        if (-not $asset) { throw "no matching file in the latest release of $repo" }
        @{ url = $asset.browser_download_url; sha = ("$($asset.digest)" -replace '^sha256:', '') }
    }

    # Downloads a zip and unpacks it to $dest. $sub: folder inside the zip to take ('*' = the only top folder).
    function Install-Zip($url, $dest, $sha256, $sub) {
        $zip = Join-Path $tmp ((Split-Path $dest -Leaf) + ".zip")
        Get-File $url $zip $sha256
        $work = "$zip.unpacked"
        if (Test-Path $work) { Remove-Item $work -Recurse -Force }
        New-Item -ItemType Directory -Force $work | Out-Null
        & "$env:SystemRoot\System32\tar.exe" -xf $zip -C $work
        if ($LASTEXITCODE) { throw "cannot unpack $zip" }
        $source = $work
        if ($sub -eq "*") { $source = (Get-ChildItem $work -Directory | Select-Object -First 1).FullName }
        elseif ($sub) { $source = Join-Path $work $sub }
        if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
        Move-Item $source $dest
    }

    function Test-Signed($file) {
        $status = (Get-AuthenticodeSignature $file).Status
        if ($status -ne "Valid") { throw "bad signature ($status): $file" }
    }

    # MSI-based installers cannot run at the same time, so they take turns (-Exclusive).
    function Invoke-Installer($file, $arguments, [switch]$Exclusive) {
        $mutex = $null
        if ($Exclusive) {
            $mutex = New-Object Threading.Mutex($false, "Global\re-toolkit-installer")
            [void]$mutex.WaitOne()
        }
        try {
            $process = Start-Process $file -ArgumentList $arguments -PassThru
            $null = $process.Handle   # without this ExitCode stays empty
            if (-not $process.WaitForExit(900000)) { throw "installer timed out: $file" }
            if (@(0, 1638, 1641, 3010) -notcontains $process.ExitCode) { throw "exit code $($process.ExitCode): $file" }
            if (@(1641, 3010) -contains $process.ExitCode) { "REBOOT" }
        } finally {
            if ($mutex) { $mutex.ReleaseMutex() }
        }
    }
}

# --- Tasks: name, "already installed?" check, work ---
$tasks = @(
    @{ Name = "Defender removal"; Done = { $false }; Work = {
        if ((Get-WindowsFeature Windows-Defender).Installed) {
            $result = Uninstall-WindowsFeature Windows-Defender
            if (-not $result.Success) { throw "Uninstall-WindowsFeature failed" }
            "REBOOT"
        }
    } }
    @{ Name = "7-Zip"; Done = { Test-Path "$env:ProgramFiles\7-Zip\7zFM.exe" }; Work = {
        $a = Get-Asset "ip7z/7zip" '-x64\.msi$'
        Get-File $a.url "$tmp\7zip.msi" $a.sha
        Invoke-Installer "msiexec.exe" "/i `"$tmp\7zip.msi`" /qn /norestart" -Exclusive
    } }
    @{ Name = "VC++ 2012"; Done = { $false }; Work = {
        $base = "https://download.microsoft.com/download/1/6/B/16B06F60-3B20-4FF2-B699-5E9B7962F9AE/VSU_4"
        foreach ($arch in "x64", "x86") {
            Get-File "$base/vcredist_$arch.exe" "$tmp\vc2012_$arch.exe"
            Test-Signed "$tmp\vc2012_$arch.exe"
            Invoke-Installer "$tmp\vc2012_$arch.exe" "/install /quiet /norestart" -Exclusive
        }
    } }
    @{ Name = "VC++ 2015-2022"; Done = { $false }; Work = {
        foreach ($arch in "x64", "x86") {
            Get-File "https://aka.ms/vs/17/release/vc_redist.$arch.exe" "$tmp\vc14_$arch.exe"
            Test-Signed "$tmp\vc14_$arch.exe"
            Invoke-Installer "$tmp\vc14_$arch.exe" "/install /quiet /norestart" -Exclusive
        }
    } }
    @{ Name = "WebView2"; Done = { Test-Path "HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}" }; Work = {
        Get-File "https://go.microsoft.com/fwlink/?linkid=2124701" "$tmp\webview2.exe"
        Test-Signed "$tmp\webview2.exe"
        Invoke-Installer "$tmp\webview2.exe" "/silent /install"
    } }
    @{ Name = "Java 25"; Done = { Test-Path "$env:RETK_TOOLS\jdk\bin\java.exe" }; Work = {
        $api = "https://api.adoptium.net/v3/assets/latest/25/hotspot?architecture=x64&image_type=jdk&os=windows&vendor=eclipse"
        $info = Invoke-RestMethod $api -UseBasicParsing
        $package = @($info)[0].binary.package
        Install-Zip $package.link "$tools\jdk" $package.checksum "*"
    } }
    @{ Name = "Ghidra"; Done = { Test-Path "$env:RETK_TOOLS\ghidra\ghidraRun.bat" }; Work = {
        $a = Get-Asset "NationalSecurityAgency/ghidra" '\.zip$'
        Install-Zip $a.url "$tools\ghidra" $a.sha "*"
    } }
    @{ Name = "x64dbg"; Done = { Test-Path "$env:RETK_TOOLS\x64dbg\x96dbg.exe" }; Work = {
        $a = Get-Asset "x64dbg/x64dbg" '^snapshot_.*\.zip$'
        Install-Zip $a.url "$tools\x64dbg" $a.sha "release"
    } }
    @{ Name = "stringsx64dbg"; Done = { Test-Path "$env:RETK_TOOLS\stringsx64dbg" }; Work = {
        $a = Get-Asset "horsicq/stringsx64dbg" '\.zip$'
        Install-Zip $a.url "$tools\stringsx64dbg" $a.sha
    } }
    @{ Name = "ScyllaHide"; Done = { Test-Path "$env:RETK_TOOLS\ScyllaHide" }; Work = {
        $a = Get-Asset "x64dbg/ScyllaHide" '\.zip$'
        Install-Zip $a.url "$tools\ScyllaHide" $a.sha
    } }
    @{ Name = "TitanHide"; Done = { Test-Path "$env:RETK_TOOLS\TitanHide" }; Work = {
        $a = Get-Asset "mrexodia/TitanHide" '\.zip$'
        Install-Zip $a.url "$tools\TitanHide" $a.sha
    } }
    @{ Name = "Detect It Easy"; Done = { Test-Path "$env:RETK_TOOLS\die\die.exe" }; Work = {
        $a = Get-Asset "horsicq/DIE-engine" '^die_win64_[\d\.]+\.zip$'
        Install-Zip $a.url "$tools\die" $a.sha
    } }
    @{ Name = "dnSpyEx"; Done = { Test-Path "$env:RETK_TOOLS\dnSpy\dnSpy.exe" }; Work = {
        $a = Get-Asset "dnSpyEx/dnSpy" '^dnSpy-net-win64\.zip$'
        Install-Zip $a.url "$tools\dnSpy" $a.sha
    } }
    # NoGPU build: renders in software, so it also starts on a server without a video card.
    @{ Name = "ImHex"; Done = { Test-Path "$env:RETK_TOOLS\imhex\imhex-gui.exe" }; Work = {
        $a = Get-Asset "WerWolv/ImHex" 'Windows-Portable-NoGPU-x86_64\.zip$'
        Install-Zip $a.url "$tools\imhex" $a.sha
    } }
    @{ Name = "Sysinternals"; Done = { Test-Path "$env:RETK_TOOLS\sysinternals\procexp.exe" }; Work = {
        Install-Zip "https://download.sysinternals.com/files/SysinternalsSuite.zip" "$tools\sysinternals"
    } }
    @{ Name = "Resource Hacker"; Done = { Test-Path "$env:RETK_TOOLS\reshacker\ResourceHacker.exe" }; Work = {
        Install-Zip "https://www.angusj.com/resourcehacker/resource_hacker.zip" "$tools\reshacker"
    } }
    @{ Name = "Wireshark"; Done = { Test-Path "$env:ProgramFiles\Wireshark\Wireshark.exe" }; Work = {
        Get-File "https://www.wireshark.org/download/win64/Wireshark-latest-x64.exe" "$tmp\wireshark.exe"
        Test-Signed "$tmp\wireshark.exe"
        Invoke-Installer "$tmp\wireshark.exe" "/S" -Exclusive
    } }
    # Npcap (packet capture for Wireshark) has no silent mode in its free edition: only download it here.
    @{ Name = "Npcap download"; Done = { (Test-Path "$env:ProgramFiles\Npcap") -or (Test-Path "$env:RETK_TOOLS\npcap-installer.exe") }; Work = {
        $page = (Invoke-WebRequest "https://npcap.com/" -UseBasicParsing).Content
        $path = [regex]::Match($page, 'dist/npcap-[\d\.]+\.exe').Value
        if (-not $path) { throw "Npcap link not found on npcap.com" }
        Get-File "https://npcap.com/$path" "$tmp\npcap.exe"
        Test-Signed "$tmp\npcap.exe"
        Move-Item "$tmp\npcap.exe" "$tools\npcap-installer.exe" -Force
    } }
    @{ Name = "Fiddler"; Done = { Test-Path "$env:LOCALAPPDATA\Programs\Fiddler\Fiddler.exe" }; Work = {
        Get-File "https://downloads.getfiddler.com/fiddler-classic/FiddlerSetup.6.0.20262.10021-latest.exe" "$tmp\fiddler.exe"
        Test-Signed "$tmp\fiddler.exe"
        Invoke-Installer "$tmp\fiddler.exe" "/S"
    } }
    @{ Name = "Wallpaper"; Done = { Test-Path "$env:RETK_TOOLS\wallpaper.jpg" }; Work = {
        Get-File "https://raw.githubusercontent.com/fosoaq/re-toolkit-setup/main/wallpaper.jpg" "$tools\wallpaper.jpg"
    } }
    @{ Name = "DuckDuckGo"; Done = { [bool](Get-AppxPackage DuckDuckGo.DesktopBrowser) }; Work = {
        $path = "manifests/d/DuckDuckGo/DesktopBrowser"
        # Assigned first: piped directly, PowerShell 5.1 passes the whole list as one object.
        $list = Invoke-RestMethod "https://api.github.com/repos/microsoft/winget-pkgs/contents/$path" -UseBasicParsing
        $version = ($list | Where-Object { $_.name -match '^[\d\.]+$' } | Sort-Object { [version]$_.name } | Select-Object -Last 1).name
        $yaml = Invoke-RestMethod "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/$path/$version/DuckDuckGo.DesktopBrowser.installer.yaml" -UseBasicParsing
        $url = [regex]::Match($yaml, 'InstallerUrl:\s*(\S+)').Groups[1].Value
        $sha = [regex]::Match($yaml, 'InstallerSha256:\s*(\S+)').Groups[1].Value
        Get-File $url "$tmp\DuckDuckGo.msixbundle" $sha
        Add-AppxPackage "$tmp\DuckDuckGo.msixbundle"
    } }
)

# --- Run everything at once ---
$jobs = @()
foreach ($task in $tasks) {
    if (& $task.Done) { Write-Host "skip  $($task.Name) (already installed)"; continue }
    $jobs += Start-Job -Name $task.Name -InitializationScript $helpers -ScriptBlock $task.Work
}
Write-Host "Running $($jobs.Count) tasks in parallel..." -ForegroundColor Cyan
while ($jobs) {
    $job = Wait-Job -Job $jobs -Any
    $seconds = [int]$timer.Elapsed.TotalSeconds
    try {
        $output = Receive-Job $job -ErrorAction Stop
        if ($output -contains "REBOOT") { $reboot = $true }
        Write-Host "ok    $($job.Name) (${seconds}s)" -ForegroundColor Green
    } catch {
        $failed += "$($job.Name): $($_.Exception.Message)"
        Write-Host "FAIL  $($job.Name) (${seconds}s): $($_.Exception.Message)" -ForegroundColor Red
    }
    $jobs = @($jobs | Where-Object { $_.Id -ne $job.Id })
    Remove-Job $job -Force
}

# --- x64dbg plugins ---
foreach ($name in "stringsx64dbg", "ScyllaHide", "TitanHide") {
    if (-not (Test-Path "$tools\x64dbg\x96dbg.exe") -or -not (Test-Path "$tools\$name")) { continue }
    try {
        foreach ($arch in @(@("x32", "*.dp32"), @("x64", "*.dp64"))) {
            $target = "$tools\x64dbg\$($arch[0])\plugins"
            New-Item -ItemType Directory -Force $target | Out-Null
            $found = @(Get-ChildItem "$tools\$name" -Recurse -Filter $arch[1])
            if (-not $found) { $failed += "$name $($arch[0]) plugin" }
            foreach ($file in $found) { Copy-Item "$($file.DirectoryName)\*" $target -Recurse -Force -ErrorAction Stop }
        }
    } catch { $failed += "$name plugin: $($_.Exception.Message)" }
}

# --- TitanHide driver: test-signing + HVCI/VBS off + sc create (NOT started) ---
# Test-signing alone is not enough: with Memory Integrity (HVCI) or Hyper-V-based
# security (VBS) on, "sc start TitanHide" fails with error 1275 ("This driver has
# been blocked from loading") before it even gets a chance to touch anything.
# Both are turned off here. This also disables Credential Guard and other VBS
# features, and needs a FULL reboot to actually take effect (a half-applied
# hypervisorlaunchtype change behaves as if nothing happened).
#
# This is unrelated to PatchGuard, and does NOT disable it: once TitanHide gets
# past this point and hooks the SSDT, x64 Windows will still very likely BSOD
# (0x109) unless PatchGuard is separately disabled first. PatchGuard is NOT
# touched here on purpose: read titanhide-patchguard.ps1 before ever starting
# the service on a rented server.
try {
    $sys = Get-ChildItem "$tools\TitanHide" -Recurse -Filter "TitanHide.sys" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $sys) { throw "TitanHide.sys not found" }
    if (-not (Get-Service TitanHide -ErrorAction SilentlyContinue)) {
        Copy-Item $sys.FullName "$env:SystemRoot\System32\drivers\TitanHide.sys" -Force -ErrorAction Stop
        sc.exe create TitanHide binPath= "$env:SystemRoot\System32\drivers\TitanHide.sys" type= kernel start= demand | Out-Null
        if ($LASTEXITCODE) { throw "sc.exe create returned $LASTEXITCODE" }
    }
    if (-not (bcdedit /enum "{current}" | Select-String "testsigning\s+Yes")) {
        bcdedit /set testsigning on | Out-Null
        if ($LASTEXITCODE) { throw "cannot enable test-signing (is Secure Boot on?)" }
        $reboot = $true
    }
    if (-not (bcdedit /enum "{current}" | Select-String "hypervisorlaunchtype\s+Off")) {
        bcdedit /set hypervisorlaunchtype off | Out-Null
        if ($LASTEXITCODE) { throw "cannot turn off hypervisorlaunchtype" }
        $reboot = $true
    }
    $hvci = "HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity"
    if ((Get-ItemProperty $hvci -Name Enabled -ErrorAction SilentlyContinue).Enabled -ne 0) {
        New-Item $hvci -Force | Out-Null
        Set-ItemProperty $hvci Enabled 0 -Type DWord
        $reboot = $true
    }
} catch { $failed += "TitanHide driver: $($_.Exception.Message)" }

# --- Java for Ghidra, PATH ---
if (Test-Path "$tools\jdk\bin\java.exe") {
    [Environment]::SetEnvironmentVariable("JAVA_HOME", "$tools\jdk", "Machine")
}
$machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
foreach ($dir in "$tools\jdk\bin", "$tools\sysinternals", "$tools\die", "$tools\dnSpy") {
    if ((Test-Path $dir) -and ($machinePath -split ";") -notcontains $dir) { $machinePath = "$($machinePath.TrimEnd(';'));$dir" }
}
[Environment]::SetEnvironmentVariable("Path", $machinePath, "Machine")

# --- Desktop shortcuts (all users) ---
$shell = New-Object -ComObject WScript.Shell
function New-Shortcut($name, $target, $arguments, $icon, [switch]$RunAsAdmin) {
    if (-not (Test-Path $target)) { return }
    $path = "$env:PUBLIC\Desktop\$name.lnk"
    $link = $shell.CreateShortcut($path)
    $link.TargetPath = $target
    $link.WorkingDirectory = Split-Path $target
    if ($arguments) { $link.Arguments = $arguments }
    if ($icon -and (Test-Path $icon)) { $link.IconLocation = "$icon,0" }
    $link.Save()
    if ($RunAsAdmin) {
        # Sets the same "Run as administrator" flag as the checkbox on a shortcut's
        # Properties > Shortcut > Advanced dialog (bit 0x20 of byte 21 in the .lnk file).
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[21] = $bytes[21] -bor 0x20
        [IO.File]::WriteAllBytes($path, $bytes)
    }
}
New-Shortcut "Ghidra" "$tools\ghidra\ghidraRun.bat" "" "$tools\ghidra\support\ghidra.ico"
New-Shortcut "x64dbg" "$tools\x64dbg\x64\x64dbg.exe"
New-Shortcut "x32dbg" "$tools\x64dbg\x32\x32dbg.exe"
New-Shortcut "Detect It Easy" "$tools\die\die.exe"
New-Shortcut "dnSpyEx" "$tools\dnSpy\dnSpy.exe"
New-Shortcut "ImHex" "$tools\imhex\imhex-gui.exe"
New-Shortcut "Resource Hacker" "$tools\reshacker\ResourceHacker.exe"
New-Shortcut "Process Explorer" "$tools\sysinternals\procexp.exe"
New-Shortcut "Process Monitor" "$tools\sysinternals\Procmon.exe"
New-Shortcut "Autoruns" "$tools\sysinternals\Autoruns.exe"
New-Shortcut "TCPView" "$tools\sysinternals\tcpview.exe"
New-Shortcut "Sysinternals" "$tools\sysinternals"
New-Shortcut "Wireshark" "$env:ProgramFiles\Wireshark\Wireshark.exe"
New-Shortcut "Fiddler" "$env:LOCALAPPDATA\Programs\Fiddler\Fiddler.exe"
New-Shortcut "7-Zip" "$env:ProgramFiles\7-Zip\7zFM.exe"
New-Shortcut "TitanHide GUI" "$tools\TitanHide\x64\TitanHideGUI.exe"
if (Test-Path "$tools\TitanHide") {
    # Just "sc start TitanHide", so it doesn't have to be typed by hand every time.
    # Starting it does NOT disable PatchGuard - read titanhide-patchguard.ps1 first.
    $titanBat = "$tools\Start-TitanHide.bat"
    Set-Content $titanBat @'
@echo off
echo Starting TitanHide.
echo PatchGuard is NOT disabled by this alone - see titanhide-patchguard.ps1 if that has not been handled.
echo A BSOD (0x109) can happen at any point from here on, not only right now.
echo.
sc start TitanHide
echo.
sc query TitanHide
echo.
pause
'@
    New-Shortcut "Start TitanHide" $titanBat "" "" -RunAsAdmin
}
$ddg = Get-AppxPackage DuckDuckGo.DesktopBrowser
if ($ddg) {
    $app = @((Get-AppxPackageManifest $ddg).Package.Applications.Application)[0]
    New-Shortcut "DuckDuckGo" "$env:SystemRoot\explorer.exe" "shell:AppsFolder\$($ddg.PackageFamilyName)!$($app.Id)" (Join-Path $ddg.InstallLocation $app.Executable)
}

# --- Dark theme, red accent, wallpaper, Explorer ---
function Set-Value($key, $name, $value, $type = "DWord") {
    if (-not (Test-Path $key)) { New-Item $key -Force | Out-Null }
    Set-ItemProperty $key $name $value -Type $type
}
$current = "HKCU:\Software\Microsoft\Windows\CurrentVersion"
Set-Value "$current\Themes\Personalize" AppsUseLightTheme 0
Set-Value "$current\Themes\Personalize" SystemUsesLightTheme 0
Set-Value "$current\Themes\Personalize" ColorPrevalence 1      # accent on Start and taskbar
Set-Value "$current\Explorer\Advanced" HideFileExt 0
Set-Value "$current\Explorer\Advanced" Hidden 1

# Red accent #E81123. Windows stores it as ABGR, the colorization values as ARGB.
Set-Value "$current\Explorer\Accent" AccentColorMenu 0xFF2311E8
Set-Value "$current\Explorer\Accent" StartColorMenu 0xFF1E0EC4
$palette = [byte[]](
    0xF8,0x9E,0xA6,0, 0xF4,0x70,0x7B,0, 0xEF,0x43,0x50,0, 0xE8,0x11,0x23,0,
    0xC4,0x0E,0x1E,0, 0x9B,0x0B,0x17,0, 0x6E,0x08,0x11,0, 0x00,0x99,0xBC,0)
Set-Value "$current\Explorer\Accent" AccentPalette $palette "Binary"
$dwm = "HKCU:\Software\Microsoft\Windows\DWM"
Set-Value $dwm AccentColor 0xFF2311E8
Set-Value $dwm ColorizationColor 0xC4E81123
Set-Value $dwm ColorizationAfterglow 0xC4E81123
Set-Value $dwm ColorPrevalence 1                                 # accent on title bars

# Wallpaper in Fit mode (style 6, not tiled), black bars around it.
$desktop = "HKCU:\Control Panel\Desktop"
Set-Value $desktop AutoColorization 0
if (Test-Path "$tools\wallpaper.jpg") {
    Set-Value $desktop WallpaperStyle "6" "String"
    Set-Value $desktop TileWallpaper "0" "String"
    Set-Value "HKCU:\Control Panel\Colors" Background "0 0 0" "String"
    Add-Type -Namespace ReToolkit -Name Desktop -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool SystemParametersInfo(int action, int param, string value, int flags);'
    # 20 = SPI_SETDESKWALLPAPER, 3 = save and notify running programs
    if (-not [ReToolkit.Desktop]::SystemParametersInfo(20, 0, "$tools\wallpaper.jpg", 3)) { $failed += "Wallpaper could not be set" }
}

# --- Result ---
$minutes = [math]::Round($timer.Elapsed.TotalMinutes, 1)
if ($failed) {
    $summary = "Finished in $minutes min. Failed:`r`n - " + ($failed -join "`r`n - ")
    Write-Warning $summary
} else {
    $summary = "All done in $minutes min."
    Write-Host $summary -ForegroundColor Green
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Set-Content "$tools\setup-result.txt" $summary

# Shown once at the next logon: what happened, plus the one installer that needs a click.
Set-Content "$tools\after-reboot.ps1" @'
Get-Content C:\Tools\setup-result.txt
if (Get-Service WinDefend -ErrorAction SilentlyContinue) { Write-Warning "Defender is still present." } else { Write-Host "Defender removed." }
if (bcdedit /enum "{current}" | Select-String "testsigning\s+Yes") { Write-Host "Test-signing is on." } else { Write-Warning "Test-signing is off." }
if ((-not (Test-Path "$env:ProgramFiles\Npcap")) -and (Test-Path C:\Tools\npcap-installer.exe)) {
    Write-Host "Installing Npcap for Wireshark: click through the installer." -ForegroundColor Yellow
    Start-Process C:\Tools\npcap-installer.exe -Verb RunAs
}
$titanHide = Get-Service TitanHide -ErrorAction SilentlyContinue
if ($titanHide -and $titanHide.Status -ne "Running") {
    Write-Host ""
    Write-Warning "TitanHide is installed but not started. There is no fully automatic PatchGuard check - before running 'sc start TitanHide', confirm by hand:"
    if (bcdedit /enum "{71A3C7FC-F751-4982-AEC1-E958357E6813}" 2>$null) {
        Write-Host "  UPGDSED's 'Patch Guard Disabled' boot entry exists. That only means it was created, not that" -ForegroundColor Yellow
        Write-Host "  THIS boot used it - confirm you picked it from the boot menu (via VNC/KVM, not RDP) just now." -ForegroundColor Yellow
    } else {
        Write-Host "  1. You saw EfiGuard's own messages on screen during THIS boot, or picked UPGDSED's 'Patch Guard" -ForegroundColor Yellow
        Write-Host "     Disabled' entry from the boot menu (titanhide-patchguard.ps1 explains how to set either up)." -ForegroundColor Yellow
    }
    Write-Host "  2. This was tested on a local VM first, or you accept the server may BSOD and need a recovery console." -ForegroundColor Yellow
    Write-Host "If either is not true, do not run 'sc start TitanHide' - use x64dbg + ScyllaHide instead." -ForegroundColor Yellow
}
'@

Stop-Transcript | Out-Null

if ($reboot -and -not $env:NO_REBOOT) {
    $runOnce = "HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce"
    if (-not (Test-Path $runOnce)) { New-Item $runOnce | Out-Null }
    Set-ItemProperty $runOnce "re-toolkit" "powershell.exe -NoExit -ExecutionPolicy Bypass -File $tools\after-reboot.ps1"
    Write-Host "Rebooting in 30 seconds. To cancel: shutdown /a" -ForegroundColor Yellow
    shutdown.exe /r /t 30 /c "re-toolkit setup: finishing installation"
} else {
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue   # restarts itself with the new theme
    if ($reboot) { Write-Host "Reboot the server to finish: Restart-Computer" -ForegroundColor Yellow }
    & ([scriptblock]::Create((Get-Content "$tools\after-reboot.ps1" -Raw)))
}
