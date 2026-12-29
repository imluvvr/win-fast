# WinFast

**Debloat, reinstall and set up Windows — fast, and without the bloat.**

WinFast is a Windows PowerShell tool that covers the whole job of getting a PC
back to a clean, fast Windows:

- **Re-install Windows** — downloads the newest Windows ISO that matches this PC
  (Windows 11 PC → Windows 11 ISO, Windows 10 PC → Windows 10 ISO), strips the
  bloat out of the image, writes it to a USB drive, and reboots straight into the
  installer. The install is unattended: no product key, no region questions, no
  account screen, and the debloat is applied again at first logon.
- **Setup Windows** — debloats the running PC (the same debloat definition the
  ISO uses), sets Cloudflare DNS and prefers IPv4, installs Brave and makes it
  the default browser before removing Edge, updates the graphics/chipset/other
  drivers unattended (with DDU when a clean slate is needed), reboots and
  verifies the drivers by itself, then offers the WinUtil app catalog for
  one-click installation.

It runs elevated, looks like Liquid Glass, and ships as one self-contained,
committed script — `WinFast.ps1` at the repo root, about 700 KB with the app
catalog and icons embedded — so it can be run on any Windows machine without
cloning anything.

## Quick start

One line, from any PowerShell (elevated or not — WinFast elevates itself):

```powershell
irm https://raw.githubusercontent.com/imluvvr/win-fast/main/WinFast.ps1 | iex
```

Or download the single file and run it:

```powershell
iwr https://raw.githubusercontent.com/imluvvr/win-fast/main/WinFast.ps1 -OutFile $env:TEMP\WinFast.ps1
& $env:TEMP\WinFast.ps1
```

Or from a cloned repo:

```powershell
.\WinFast.ps1
```

The home screen has the two choices: **Re-install Windows** and **Setup Windows**.

Everything WinFast writes stays under `%ProgramData%\WinFast` (logs, cached ISO
and installers, state, and the script copy the post-reboot task runs), so none
of these leaves anything loose in the current folder.

A piped run (`irm ... | iex`) has no file behind it, and both the elevated
relaunch and the post-reboot resume task need one. In that case WinFast fetches
the same script once from the URL above into
`%ProgramData%\WinFast\WinFast.ps1` and launches that. Starting from a file
skips the fetch.

### Requirements

- Windows 10 (1809+) or Windows 11, 64-bit.
- Internet access for the ISO download, Brave, WinGet apps and vendor drivers.
- Administrator rights (WinFast relaunches elevated if it is not).
- PowerShell 5.1 (the Windows built-in PowerShell). Running it from PowerShell 7
  works: WinFast relaunches itself under Windows PowerShell for the WPF window
  and DISM/AppX work.

## Re-install Windows

1. **ISO** — asks Microsoft's download service for the current multi-edition ISO
   for this Windows version and language, preferring a previously downloaded one
   in `%ProgramData%\WinFast\cache\iso`.
2. **Clean installer** — mounts the ISO, copies it, removes the provisioned bloat
   AppX packages from `install.wim` (so a new profile never gets Clipchamp,
   Copilot, Bing News, Widgets, Teams…), writes `autounattend.xml` (skips the
   setup questions, pre-creates a local admin account, disables the Windows 11
   hardware checks), and `sources\ei.cfg` for the edition matching this PC.
3. **USB** — lists removable USB disks. If none is plugged in, a modal asks for
   one and closes by itself when a drive appears. Picking a drive shows a
   confirmation with its name and size, because **everything on the drive is
   erased**. The drive is wiped and formatted FAT32; an `install.wim` over 4 GB
   is split into `.swm` parts automatically.
4. **Reboot** — on UEFI systems WinFast sets a one-time firmware boot sequence to
   the USB drive with `bcdedit`, so the restart goes straight into Windows Setup.
   When the firmware cannot be pointed at the stick, an instruction modal names
   the vendor's boot-menu key (F12 / F9 / Esc / F11) and waits for
   **I Understand** before rebooting into firmware settings.

## Setup Windows

Stages, in order, with progress shown on screen (and in the log box):

| Stage | What it does |
| --- | --- |
| Scan | Startup entries, services, bloat apps, network adapters, AI features, hardware |
| Debloat | Registry, services, AppX, scheduled tasks, BitLocker, hibernation, Recall, OneDrive, Razer block, Widgets; Cloudflare DNS `1.1.1.1`/`1.0.0.1` with DNS-over-HTTPS and IPv4 preferred (IPv6 stays on) |
| Browser | Installs Brave, sets it default for web protocols and HTML files (UserChoice hash + `regini`), removes Microsoft Edge |
| Drivers | NVIDIA (lookup API), AMD (Adrenalin + chipset), Intel graphics, missing/erroring devices (Windows Update); DDU before a GPU install when the old driver is Microsoft's basic driver or faulted |
| Reboot | Registers a one-time logon task (`WinFast-Resume`), restarts so drivers load |
| Verify | Runs from that task: checks device status, removes the task, continues to apps |
| Apps | Categorized WinUtil catalog (~240 apps) with search; installs quietly with WinGet (Chocolatey fallback) |

Everything in the debloat is reversible and chosen to leave Windows fully usable:
`Bluetooth`, `Audio`, `Print Spooler`, `Smart Card`, `Windows Update` and the
network stack are untouched; services are set to *Manual* (start on demand) where
possible.

## Project layout

```
Compile.ps1               builds WinFast.ps1 from the sources
assets/WinFast.xaml       the glass interface (WPF)
config/debloat.json       the one debloat definition (ISO + live)
config/apps.json          the app catalog (WinUtil list, MIT)
config/icons/             48x48 app icons (embedded into the script at compile time)
src/Core/                 environment, native interop, state, threading, debloat
src/UI/                   glass backdrop, interface wiring
src/Reinstall/            ISO download + modify, USB, boot, reinstall flow
src/Setup/                scan, network, browser, drivers, apps, setup flow
src/Main.ps1              entry point: elevation, init, UI thread / headless
tests/                    Pester tests (run on any platform with pwsh 7)
WinFast.ps1               generated (committed) single-file script — do not edit
```

### Build

```powershell
.\Compile.ps1            # compiles; fails on syntax errors
.\Compile.ps1 -Run       # compiles and launches (Windows)
```

### Tests

```powershell
pwsh -File tests/Run-Tests.ps1
```

The tests compile the script first and then exercise the platform-independent
parts: embedded data, the UserChoice hash vector, the unattended answer file
(including that the first-logon script parses), ISO edition selection, driver
version comparison and app filtering. They run on Linux/macOS with PowerShell 7
as well as on Windows.

`WinFast.ps1 -Headless` runs the same embedded-data checks in the compiled
script itself and prints a JSON summary (exit code 1 on failure).

## Credits

- **[WinUtil](https://github.com/ChrisTitusTech/winutil)** by Chris Titus Tech
  (MIT) — the app catalog (`config/apps.json` and icons), the debloat values and
  the unattended-install ideas. `config/debloat.json` marks where values follow
  WinUtil's tested tweaks.
- **[Fido](https://github.com/pbatard/Fido)** by Pete Batard (GPL-3.0) — the
  protocol for Microsoft's ISO download service (the session/`mdt.js` handshake),
  reimplemented here.
- **Christoph Kolbicz's SetUserFTA / [PS-SFTA](https://github.com/DanysysTeam/PS-SFTA)** —
  the reverse-engineered UserChoice hash algorithm, and the `regini.exe`
  technique (`FTA-Manager`) for setting associations past UCPD.
- **[Display Driver Uninstaller](https://www.wagnardsoft.com/)** by Wagnardsoft
  — used for clean graphics driver installs.

## What was verified, and where

This project was developed on Linux, so the Windows-only surfaces (the WPF
window, DISM servicing, DiskPart, the boot entry) are written against the
documented behaviour and can only be fully exercised on a Windows machine.

What *is* verified by the tests and the headless self-check on any platform:

- that the compiled script runs piped from a string (the `irm | iex` path) and
  resolves a local copy of itself to relaunch from;
- the app catalog, debloat config and embedded icon map (242 apps, 44 registry
  values, 19 services, 27 AppX, 11 tasks, 7 actions);
- the UserChoice hash against the published test vector (`PCCqEmkvW2Y=`);
- the generated `autounattend.xml` (valid XML, image index, local account) and
  that its first-logon PowerShell script parses cleanly;
- ISO edition and language selection (edition names map to `ei.cfg` ids;
  cultures map to Microsoft's SKU language names);
- driver version comparison and GPU/PnP vendor detection;
- the worker pool: job bodies see WinFast's functions, the shared state and the
  embedded configs; a throwing job does not stop the others.

The live Microsoft ISO download flow was also exercised from this repository
against Microsoft's download service (a Windows 11 and a Windows 10 ISO URL
resolved, and the first 32 KB of the Windows 10 ISO returned the `CD001` ISO
signature), and the NVIDIA driver lookup was run against NVIDIA's public lookup
service (a current driver URL resolved for an RTX 4090).

Not exercised here: the WPF window rendering, `Mount-DiskImage` / DISM servicing
of `install.wim`, DiskPart formatting, the `bcdedit` boot sequence, USO/Windows
Update driver installation, and the reboot/resume task on real hardware. Treat
the first Windows run as the real acceptance test.

## Follow-ups

- **Intel graphics driver lookup**: Intel's download pages reject non-browser
  clients, so the Intel lookup is best-effort; when it finds nothing, the Intel
  GPU falls back to Windows Update. An offline catalog (like NVIDIA's lookup API)
  would make it as reliable as the other two vendors.
- **DDU archive name**: it is pinned to a release URL with the latest-release
  fallback by reading the GitHub API; a stable redirect would remove the API call.
- **Restore point**: the brief did not ask for one; the uninstallable changes are
  registry values and store apps, so a pre-run restore point would be a nice
  optional toggle.
