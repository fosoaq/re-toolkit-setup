# setup.ps1 - reverse engineering toolkit for Windows Server 2022
# Run in PowerShell as Administrator

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole("Administrators")
if (-not $admin) { Write-Warning "Run PowerShell as Administrator."; return }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ProgressPreference = "SilentlyContinue"
$failed = @()
$tools  = "C:\Tools"
$tmp    = "$tools\_downloads"
New-Item -ItemType Directory -Force $tmp | Out-Null

# --- 1. Defender (removed completely, needs reboot) ---
try {
    Set-MpPreference -DisableRealtimeMonitoring $true -ErrorAction SilentlyContinue
    Uninstall-WindowsFeature Windows-Defender -ErrorAction Stop | Out-Null
} catch { $failed += "Defender removal" }

# --- 2. Chocolatey ---
$choco = "$env:ProgramData\chocolatey\bin\choco.exe"
if (-not (Test-Path $choco)) {
    Set-ExecutionPolicy Bypass -Scope Process -Force
    Invoke-RestMethod https://community.chocolatey.org/install.ps1 | Invoke-Expression
}

# --- 3. Programs ---
$packages = @(
    "7zip", "vcredist2012", "vcredist140", "webview2-runtime",
    "ghidra", "x64dbg.portable", "die", "dnspyex", "imhex",
    "sysinternals", "wireshark", "fiddler", "reshack"
)
foreach ($p in $packages) {
    & $choco install $p -y --no-progress
    if ($LASTEXITCODE -notin 0, 1641, 3010) { $failed += $p }
}

# --- 4. x64dbg plugins (and TitanHide files) ---
$dbg = Get-ChildItem "$env:ProgramData\chocolatey\lib\x64dbg.portable" -Recurse -Filter x64dbg.exe -ErrorAction SilentlyContinue | Select-Object -First 1
$dbgRoot = if ($dbg) { $dbg.Directory.Parent.FullName }

function Get-GitHubRelease($repo, $name) {
    $releases = Invoke-RestMethod "https://api.github.com/repos/$repo/releases"
    $asset = $releases | ForEach-Object { $_.assets } | Where-Object { $_.name -match '\.(zip|7z)$' } | Select-Object -First 1
    if (-not $asset) { throw "No release archive for $repo" }
    $file = Join-Path $tmp $asset.name
    Invoke-WebRequest $asset.browser_download_url -OutFile $file -UseBasicParsing
    $dest = Join-Path $tools $name
    & "$env:ProgramFiles\7-Zip\7z.exe" x $file "-o$dest" -y | Out-Null
    return $dest
}

$plugins = @{
    "stringsx64dbg" = "horsicq/stringsx64dbg"
    "ScyllaHide"    = "x64dbg/ScyllaHide"
    "TitanHide"     = "mrexodia/TitanHide"
}
foreach ($name in $plugins.Keys) {
    try {
        $dir = Get-GitHubRelease $plugins[$name] $name
        if (-not $dbgRoot) { throw "x64dbg not found" }
        foreach ($arch in @(@("x32", "*.dp32"), @("x64", "*.dp64"))) {
            $target = Join-Path $dbgRoot "$($arch[0])\plugins"
            New-Item -ItemType Directory -Force $target | Out-Null
            $found = @(Get-ChildItem $dir -Recurse -Filter $arch[1])
            if (-not $found) { $failed += "$name $($arch[0]) plugin" }
            foreach ($f in $found) { Copy-Item "$($f.DirectoryName)\*" $target -Recurse -Force }
        }
    } catch { $failed += $name }
}

# --- 4b. TitanHide driver: test-signing + sc create/start ---
# This loads the driver, but WITHOUT PatchGuard disabled, x64 Windows will
# very likely BSOD (0x109) the moment TitanHide hooks the SSDT.
# PatchGuard is NOT touched here on purpose — see titanhide-patchguard.ps1
# and read it before ever running that one on a rented server.
try {
    $sys = Get-ChildItem "$tools\TitanHide" -Recurse -Filter "TitanHide.sys" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($sys) {
        Copy-Item $sys.FullName "$env:SystemRoot\System32\drivers\TitanHide.sys" -Force
        bcdedit /set testsigning on | Out-Null
        sc.exe create TitanHide binPath= "$env:SystemRoot\System32\drivers\TitanHide.sys" type= kernel start= demand | Out-Null
        Write-Host "TitanHide copied and registered as a service (not started)." -ForegroundColor Yellow
        Write-Host "Start it only after testsigning takes effect (reboot) and PatchGuard is handled: sc start TitanHide" -ForegroundColor Yellow
    } else { $failed += "TitanHide.sys not found in release" }
} catch { $failed += "TitanHide service setup" }

# --- 5. DuckDuckGo browser (URL taken from the winget repository) ---
try {
    $api = "https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/d/DuckDuckGo/DesktopBrowser"
    $ver = Invoke-RestMethod $api | Where-Object { $_.name -match '^[\d\.]+$' } |
        Sort-Object { [version]$_.name } | Select-Object -Last 1
    $yaml = Invoke-RestMethod $ver.url | Where-Object { $_.name -like "*.installer.yaml" }
    $text = Invoke-RestMethod $yaml.download_url
    $url  = [regex]::Match($text, 'InstallerUrl:\s*(\S+)').Groups[1].Value
    Invoke-WebRequest $url -OutFile "$tmp\DuckDuckGo.msix" -UseBasicParsing
    Add-AppxPackage "$tmp\DuckDuckGo.msix" -ErrorAction Stop
} catch { $failed += "DuckDuckGo (install manually: duckduckgo.com/windows)" }

# --- 6. Theme and Explorer ---
$theme = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"
New-Item $theme -ErrorAction SilentlyContinue | Out-Null
Set-ItemProperty $theme AppsUseLightTheme 0
Set-ItemProperty $theme SystemUsesLightTheme 0
$exp = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
Set-ItemProperty $exp HideFileExt 0
Set-ItemProperty $exp Hidden 1

# --- Result ---
if ($failed) { Write-Warning ("Failed: " + ($failed -join ", ")) } else { Write-Host "All done." -ForegroundColor Green }
Write-Host "Reboot the server to finish: Restart-Computer"
