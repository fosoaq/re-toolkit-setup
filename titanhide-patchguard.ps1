# titanhide-patchguard.ps1
#
# READ BEFORE RUNNING.
#
# This is NOT part of setup.ps1. Run it manually, by itself.
#
# Why this exists: TitanHide hooks the SSDT, and PatchGuard on x64
# Windows detects that and crashes the system with BSOD 0x109
# (CRITICAL_STRUCTURE_CORRUPTION), usually within minutes of the
# driver starting. For TitanHide to actually work, PatchGuard has
# to be disabled first. There is no way to do that from inside a
# running Windows: it has to happen earlier, at boot time, before
# the kernel it would protect is even loaded. This script uses one
# of two different tools, picked automatically by the boot mode
# this specific machine uses:
#
#   - UEFI boot: EfiGuard. A UEFI driver that patches the kernel
#     at every boot, before Windows starts. Lives in the EFI
#     System Partition.
#   - Legacy BIOS boot: UPGDSED. Copies the kernel and boot loader,
#     patches the copies, and adds them as a NEW, separate boot
#     menu entry ("Patch Guard Disabled") alongside your existing,
#     untouched one. Needs bcdedit's boot menu, not an EFI partition.
#
# Why this is risky specifically on a rented VDS, not a home PC:
#   - Both methods act before Windows boots, when RDP is not yet
#     available. If something goes wrong, you have no RDP to fix it
#     with - only whatever console the provider's panel gives you
#     (VNC/KVM/ISO), if any.
#   - UPGDSED's new boot entry is NOT made the default, so a normal
#     reboot still boots your original, unpatched Windows by itself.
#     But that also means testing it at all needs a VNC/KVM console
#     to pick the other entry from the boot menu within its 10
#     second timeout - RDP alone cannot do this, since it is not
#     available before the OS has booted.
#   - EfiGuard, by contrast, patches every boot by default. A bad
#     EFI write can leave the server needing the provider's rescue
#     console or support ticket to recover, and some providers don't
#     offer either.
#
# So: test whichever one applies here FIRST on a local VM
# (VirtualBox/VMware/Hyper-V), where you can reach the virtual
# firmware/boot menu and roll back with a snapshot. Move to the VDS
# only once it survives several reboots there, and only once you've
# confirmed (for UPGDSED) that the provider's panel actually gives
# you a VNC/KVM console, or (for EfiGuard) that it has a recovery
# console/ISO.
#
# If that sounds too risky for a production server, use x64dbg +
# ScyllaHide instead of TitanHide (a plugin, no driver, no
# PatchGuard involved at all). It's already installed by setup.ps1
# and covers most of the same ground (hiding the debugger from
# anti-debug checks).
#
# ---------------------------------------------------------------------

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole("Administrators")
if (-not $admin) { Write-Warning "Run PowerShell as Administrator."; return }

Write-Host "This changes how the system boots. Without console access (not RDP), the server could become unbootable or you may be unable to test the patched boot path at all." -ForegroundColor Red
$confirm = Read-Host "Tested on a local VM, and confirmed this server's console access, and ready to proceed here? (yes/no)"
if ($confirm -ne "yes") { Write-Host "Stopped."; return }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$tmp = "C:\Tools\_downloads"
New-Item -ItemType Directory -Force $tmp | Out-Null

# Which boot mode does this machine actually use? Confirm-SecureBootUEFI only
# succeeds on UEFI firmware; on legacy BIOS it throws, which is how we tell.
try {
    $sb = Confirm-SecureBootUEFI -ErrorAction Stop
    $isUEFI = $true
} catch {
    $isUEFI = $false
}

if ($isUEFI) {
    # --- UEFI: EfiGuard ---
    if ($sb -eq $true) {
        Write-Warning "Secure Boot is on. EfiGuard will not work until it's turned off in UEFI/the provider's panel."
        return
    }

    # Pinned to a specific, inspected release rather than "latest": GitHub reports no
    # checksum at all for this repo's release assets, so the download is verified
    # against a hash computed by hand ahead of time instead - which only means
    # something for a release actually inspected first, not whatever is newest.
    $tag = "v1.4"
    $expectedSha = "1F79D41015C3ED4E05F94DAEDFFCA80D811D9E48F45144C2A8B35F09CD92A33F"
    $release = Invoke-RestMethod "https://api.github.com/repos/Mattiwatti/EfiGuard/releases/tags/$tag"
    $asset = $release.assets | Where-Object { $_.name -match '\.zip$' } | Select-Object -First 1
    if (-not $asset) { Write-Warning "No $tag release archive found for EfiGuard. Stopped."; return }
    $zip = Join-Path $tmp $asset.name
    Invoke-WebRequest $asset.browser_download_url -OutFile $zip -UseBasicParsing
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $expectedSha) {
        Write-Warning "Checksum mismatch on the EfiGuard download. Stopped without extracting it."
        return
    }
    $dest = "C:\Tools\EfiGuard"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    Expand-Archive $zip $dest -Force
    # The zip has its own top-level folder inside it; move its contents up so the
    # paths printed below ($dest\EFI\..., $dest\EfiDSEFix.exe) are actually correct.
    $inner = Get-ChildItem $dest -Directory | Select-Object -First 1
    if ($inner) { Get-ChildItem $inner.FullName | Move-Item -Destination $dest -Force; Remove-Item $inner.FullName -Force }

    Write-Host ""
    Write-Host "EfiGuard downloaded to $dest." -ForegroundColor Yellow
    Write-Host "EfiGuard writes no log file. The only way to confirm it ran is to watch the screen at boot." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "From here, do this BY HAND:" -ForegroundColor Yellow
    Write-Host "  1. Follow the official installation steps: https://github.com/Mattiwatti/EfiGuard#installation"
    Write-Host "     ('Booting the loader' is simplest: rename EFI/Boot/Loader.efi to bootx64.efi,"
    Write-Host "     put it with EfiGuardDxe.efi on the ESP or a USB stick, and boot from that.)"
    Write-Host "  2. Reboot. Watch the screen: EfiGuard prints its own messages before Windows starts."
    Write-Host "     If you don't see them, PatchGuard is still active - STOP, do not go further."
    Write-Host "  3. If you used the default SetVariable hook, run from an Administrator prompt:"
    Write-Host "     $dest\EfiDSEFix.exe -d"
    Write-Host "  4. Only now: sc start TitanHide"
    Write-Host "  5. Check it is actually running and not silently dead: sc query TitanHide"
} else {
    # --- Legacy BIOS: UPGDSED ---
    # Pinned to a specific, inspected release rather than "latest": this is an
    # unsigned, actively-developed tool that patches the kernel, so a version
    # jump should be a deliberate choice, not something this script does for you.
    $tag = "v1.2.3"
    $sevenZip = "$env:ProgramFiles\7-Zip\7z.exe"
    if (-not (Test-Path $sevenZip)) {
        Write-Warning "7-Zip is not installed ($sevenZip not found). Run setup.ps1 first, or install 7-Zip by hand. Stopped."
        return
    }

    $release = Invoke-RestMethod "https://api.github.com/repos/hfiref0x/UPGDSED/releases/tags/$tag"
    $asset = $release.assets | Where-Object { $_.name -match '\.7z$' } | Select-Object -First 1
    if (-not $asset) { Write-Warning "No $tag release archive found for UPGDSED. Stopped."; return }
    $archive = Join-Path $tmp $asset.name
    Invoke-WebRequest $asset.browser_download_url -OutFile $archive -UseBasicParsing
    # UPGDSED.sha256 in the repo does not match this release's actual binary (checked by hand,
    # it looks stale), so the download is verified against the hash GitHub itself reports for
    # the asset instead - that still catches a corrupted or tampered-with transfer.
    $expectedSha = ("$($asset.digest)" -replace '^sha256:', '')
    if (-not $expectedSha -or (Get-FileHash $archive -Algorithm SHA256).Hash -ne $expectedSha.ToUpper()) {
        Write-Warning "Checksum mismatch on the UPGDSED download. Stopped without extracting or running it."
        return
    }

    $dest = "C:\Tools\UPGDSED"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    & $sevenZip x $archive "-o$dest" -y | Out-Null
    $patchExe = Get-ChildItem $dest -Recurse -Filter "patch.exe" | Select-Object -First 1
    if (-not $patchExe) { Write-Warning "patch.exe not found after extracting UPGDSED. Stopped."; return }

    Write-Host ""
    Write-Host "UPGDSED $tag downloaded and verified against GitHub's own checksum for the file." -ForegroundColor Yellow
    Write-Host "It is NOT code-signed: that's expected for this kind of tool, not a sign of tampering." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "What happens next: patch.exe makes PATCHED COPIES of the kernel and boot loader," -ForegroundColor Yellow
    Write-Host "then adds them as a new, separate boot menu entry named 'Patch Guard Disabled'." -ForegroundColor Yellow
    Write-Host "Your current, unpatched Windows is left as-is and stays the default - a plain" -ForegroundColor Yellow
    Write-Host "reboot with no one watching the boot menu will boot that, not the patched one." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "It runs in this console. Read what it prints; press Enter when it asks to exit." -ForegroundColor Yellow
    Read-Host "Press Enter to run patch.exe now, or Ctrl+C to stop"
    & $patchExe.FullName

    Write-Host ""
    Write-Host "patch.exe always exits with code 0, success or failure - judge by what it printed above, not by that." -ForegroundColor Yellow
    Write-Host "From here, do this BY HAND:" -ForegroundColor Yellow
    Write-Host "  1. Reboot. A boot menu appears with a 10 second timeout."
    Write-Host "     Doing nothing boots your normal, unpatched Windows - PatchGuard stays ON, which is safe."
    Write-Host "  2. To actually test the patched path, use your provider's VNC/KVM/serial console"
    Write-Host "     (not RDP - it isn't available this early) to pick 'Patch Guard Disabled' in time."
    Write-Host "     If the panel has no such console, you cannot test or use this method on this server."
    Write-Host "  3. If it boots, confirm the entry is there: bcdedit /enum {71A3C7FC-F751-4982-AEC1-E958357E6813}"
    Write-Host "     This only confirms the entry exists, not that PatchGuard is truly off - there is no"
    Write-Host "     reliable automatic check for that, same as with EfiGuard."
    Write-Host "  4. Only now, having booted the patched entry: sc start TitanHide"
    Write-Host "  5. Check it is actually running and not silently dead: sc query TitanHide"
    Write-Host ""
    Write-Host "To remove it later: bcdedit /delete {71A3C7FC-F751-4982-AEC1-E958357E6813}, then delete"
    Write-Host "%systemroot%\system32\ntkrnlmp.exe and osloader.exe."
}

Write-Host ""
Write-Host "Do all of this on a local VM first. Move to the VDS only once it survives several reboots there." -ForegroundColor Red
