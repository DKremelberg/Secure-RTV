$ErrorActionPreference = "Stop"
$Distro = "Debian"
$InstallDir = "Secure-RTV-0.1.29"

Write-Host "Secure RTV 0.1.29 - Windows/WSL2 installer" -ForegroundColor Cyan

if (-not (Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue)) {
    throw "NVIDIA Windows driver / nvidia-smi.exe was not found. Install a current NVIDIA Windows driver first."
}

$wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
if (-not $wsl) {
    Write-Host "WSL is not installed. Requesting WSL + Debian installation..." -ForegroundColor Yellow
    wsl.exe --install -d $Distro
    Write-Host "Windows may require a restart. After restarting, open Debian once to create your Linux username, then rerun this script."
    exit 0
}

$distros = (wsl.exe -l -q) -replace "`0", ""
if ($distros -notcontains $Distro) {
    Write-Host "Installing Debian under WSL2..." -ForegroundColor Yellow
    wsl.exe --install -d $Distro
    Write-Host "If Windows requests a restart, restart and rerun this script. Otherwise open Debian once, create your Linux username, and rerun this script."
    exit 0
}

Write-Host "Updating WSL..."
wsl.exe --update | Out-Host

Write-Host "Ensuring Debian is running under WSL2..."
wsl.exe --set-version $Distro 2 | Out-Host
if ($LASTEXITCODE -ne 0) { throw "Could not configure Debian as WSL2." }

$DebianVersion = (wsl.exe -d $Distro -- cat /etc/debian_version | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $DebianVersion -notmatch '^12(?:\.|$)') {
    throw "Secure RTV 0.1.29 requires a Debian 12 (Bookworm) x64 WSL2 distro named Debian. Found: $DebianVersion"
}

$PackageRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$LinuxSource = (wsl.exe -d $Distro -- wslpath -a $PackageRoot).Trim()
if (-not $LinuxSource) { throw "Could not translate the package path into WSL." }

Write-Host "Copying release into the Linux filesystem for better performance..."
$QuotedLinuxSource = "'" + $LinuxSource.Replace("'", "'\''") + "'"
$copyCommand = "set -e; mkdir -- ~/$InstallDir || { echo 'Secure RTV destination already exists or could not be created. Move any existing copy to a backup before retrying.' >&2; exit 1; }; cp -a -- $QuotedLinuxSource/. ~/$InstallDir/; chmod +x ~/$InstallDir/scripts/*.sh"
wsl.exe -d $Distro -- bash -lc $copyCommand | Out-Host
if ($LASTEXITCODE -ne 0) { throw "Could not copy the release into WSL." }

Write-Host "Starting the Linux/WSL Secure RTV installer..." -ForegroundColor Cyan
Write-Host "You may be prompted for your Debian sudo password."
$installCommand = "cd ~/$InstallDir && ./scripts/install.sh"
wsl.exe -d $Distro -- bash -lc $installCommand | Out-Host
if ($LASTEXITCODE -ne 0) { throw "Secure RTV installation failed. Review the installer output above." }

Write-Host "Installation complete." -ForegroundColor Green
Write-Host "Launch with: .\windows\Run-SecureRTV-WSL2.ps1"
