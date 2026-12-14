# re-toolkit-setup

![Ghidra](https://img.shields.io/badge/Ghidra-CC0000?style=flat-square)
![x64dbg](https://img.shields.io/badge/x64dbg-2B2B2B?style=flat-square)
![Wireshark](https://img.shields.io/badge/Wireshark-1679A7?style=flat-square)
![dnSpyEx](https://img.shields.io/badge/dnSpyEx-68217A?style=flat-square)
![Detect It Easy](https://img.shields.io/badge/Detect%20It%20Easy-2E7D32?style=flat-square)
![ImHex](https://img.shields.io/badge/ImHex-3949AB?style=flat-square)
![TitanHide](https://img.shields.io/badge/TitanHide-8B0000?style=flat-square)
![PowerShell](https://img.shields.io/badge/PowerShell-5391FE?style=flat-square)

Windows Server bootstrap for reverse engineering, written for Windows Server 2022.

This is my personal setup, shared as is. It is tailored to my own needs, so read the scripts before running them.

## What it does

- **Removes Windows Defender** completely.
- Downloads and installs everything in parallel, straight from the vendors: Java 25, Ghidra, x64dbg, Detect It Easy, dnSpyEx, ImHex, Sysinternals, Wireshark, Fiddler, Resource Hacker, 7-Zip and runtimes.
- Adds the stringsx64dbg, ScyllaHide and TitanHide plugins to x64dbg.
- **Turns on test-signing, turns off HVCI/VBS** (needed just for the driver to load, not for PatchGuard), and registers the TitanHide driver as a service, without starting it.
- Installs the DuckDuckGo browser, creates desktop shortcuts (including "Start TitanHide", a one-click `sc start TitanHide`), switches to the dark theme with a red accent, sets the wallpaper (Fit), and shows hidden files and file extensions.
- **Reboots the server by itself** when needed (30 seconds notice, `shutdown /a` cancels). To disable: `$env:NO_REBOOT = 1` before running.

After the next logon it shows the result and opens the Npcap installer, which Wireshark needs for capturing and which has to be clicked through by hand.

Use it only on a machine dedicated to analysis. The log is in `C:\Tools\setup.log`.

> **Do not start TitanHide with PatchGuard active:** the system will very likely crash (BSOD 0x109). Read the header of `titanhide-patchguard.ps1` first. It changes how the system boots (EfiGuard on UEFI, UPGDSED on legacy BIOS) and can leave a remote server unbootable, or in UPGDSED's case, untestable without a VNC/KVM console from the provider.

## Usage

Run in PowerShell as Administrator, using **one** of the two commands.

From GitHub:

```powershell
irm https://raw.githubusercontent.com/fosoaq/re-toolkit-setup/main/setup.ps1 | iex
```

From GitLab:

```powershell
irm https://gitlab.com/fosoaq/re-toolkit-setup/-/raw/main/setup.ps1 | iex
```

## Files

- `setup.ps1`: the toolkit installer and system tweaks.
- `wallpaper.jpg`: the desktop wallpaper.
- `titanhide-patchguard.ps1`: optional, run by hand. Downloads EfiGuard (UEFI) or UPGDSED (legacy BIOS), whichever matches the machine, so that PatchGuard can be disabled for TitanHide.
