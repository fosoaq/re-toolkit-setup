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
# to be disabled. The only working way on modern Windows is
# EfiGuard: it replaces the bootloader at the UEFI level, before
# Windows even starts.
#
# Why this is risky specifically on a rented VDS, not a home PC:
#   - EfiGuard has to be installed INTO the EFI System Partition,
#     i.e. before Windows boots. If the system fails to come up
#     after that, you have no physical access to the server to get
#     into BIOS/UEFI or boot from a USB drive and roll it back.
#   - Fixing it means going through the provider's panel (if it
#     even has a recovery console/ISO) or a support ticket. Some
#     providers don't offer that at all.
#   - Secure Boot must be off. On a VDS this is often not even
#     exposed in the panel, so EfiGuard may simply not be possible,
#     and you'd only find that out after something already broke.
#
# So: test this FIRST on a local VM (VirtualBox/VMware/Hyper-V) on
# your own machine, where you can reach the virtual firmware
# settings and roll back with a snapshot. Only move it to the VDS
# once it survives several reboots there, and only if the provider
# confirms it has a recovery console.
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

Write-Host "This changes the system bootloader. Without recovery console access, the server could become unbootable." -ForegroundColor Red
$confirm = Read-Host "Tested on a local VM and ready to proceed on this machine? (yes/no)"
if ($confirm -ne "yes") { Write-Host "Stopped."; return }

# 1. Secure Boot must already be off in the host's UEFI/firmware -
#    that can't be toggled from here, it happens before Windows boots.
try { $sb = Confirm-SecureBootUEFI -ErrorAction Stop }
catch {
    Write-Warning "Cannot read the Secure Boot state (legacy BIOS boot?). EfiGuard needs UEFI. Stopped."
    return
}
if ($sb -eq $true) {
    Write-Warning "Secure Boot is on. EfiGuard will not work until it's turned off in UEFI/the provider's panel."
    return
}

# 2. Download EfiGuard
$tmp = "C:\Tools\_downloads"
New-Item -ItemType Directory -Force $tmp | Out-Null
$releases = Invoke-RestMethod "https://api.github.com/repos/Mattiwatti/EfiGuard/releases"
$asset = $releases[0].assets | Where-Object { $_.name -match '\.zip$' } | Select-Object -First 1
$zip = Join-Path $tmp $asset.name
Invoke-WebRequest $asset.browser_download_url -OutFile $zip -UseBasicParsing
$dest = "C:\Tools\EfiGuard"
Expand-Archive $zip $dest -Force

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
Write-Host "     $dest\Application\EfiDSEFix.exe -d"
Write-Host "  4. Only now: sc start TitanHide"
Write-Host "  5. Check it is actually running and not silently dead: sc query TitanHide"
Write-Host ""
Write-Host "Do all of this on a local VM first. Move to the VDS only once it survives several reboots there." -ForegroundColor Red
