# Secure RTV on Windows 11

Secure RTV uses Linux Bubblewrap namespaces as a mandatory security boundary. The Windows package therefore runs through **WSL2 + WSLg**, rather than weakening the application with a separate unsandboxed native Windows worker.

## Quick start

Use a Debian 12 (Bookworm) x64 WSL2 distribution named `Debian`. The Windows installer preserves any existing `~/Secure-RTV-0.1.29` directory and stops if it already exists.

1. Install the latest NVIDIA Windows driver.
2. Extract this release to a normal Windows folder.
3. Open **PowerShell** in the extracted folder.
4. If PowerShell blocks local scripts for this window only, run:

   ```powershell
   Set-ExecutionPolicy -Scope Process Bypass
   ```

5. Run:

   ```powershell
   .\windows\Install-SecureRTV-WSL2.ps1
   ```

6. If Windows installs WSL/Debian or requests a restart, complete that step, open Debian once to create your Linux username/password, and rerun the installer.
7. After installation, launch with:

   ```powershell
   .\windows\Run-SecureRTV-WSL2.ps1
   ```

The installer copies Secure RTV into the WSL Linux filesystem before installation because model and compilation I/O is substantially better there than under `/mnt/c`.

Do **not** install a Linux NVIDIA display driver inside WSL. The Windows NVIDIA driver exposes CUDA to WSL. The Secure RTV setup installs only the CUDA compiler/toolkit needed to build SageAttention locally.
