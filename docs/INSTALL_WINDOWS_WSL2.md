# Windows 11 Installation via WSL2

Secure RTV requires the Linux Bubblewrap namespace boundary, so the Windows release runs under WSL2 + WSLg.

## Prerequisites

Use a Debian 12 (Bookworm) x64 WSL2 distribution named `Debian`. The Windows installer preserves any existing `~/Secure-RTV-0.1.29` directory and stops if it already exists.

- Windows 11
- NVIDIA GPU supported by CUDA on WSL
- Current NVIDIA Windows driver
- Enough SSD space for WSL, models, conversion, build caches, and recordings

Do not install a Linux NVIDIA display driver inside WSL. The Windows driver exposes CUDA into WSL.

## Install

Extract the Windows package, open PowerShell in the extracted folder, and run:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\windows\Install-SecureRTV-WSL2.ps1
```

The script uses Debian under WSL2, copies the project into the Linux filesystem, then runs the Linux installer.

If WSL or Debian is newly installed, Windows may require a restart and Debian may ask you to create a Linux username/password. Complete that initialization and rerun the PowerShell installer.

## Launch

```powershell
.\windows\Run-SecureRTV-WSL2.ps1
```

WSLg supplies the Linux GUI on Windows 11.
