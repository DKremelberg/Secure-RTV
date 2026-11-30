$ErrorActionPreference = "Stop"
$Distro = "Debian"
$InstallDir = "Secure-RTV-0.1.29"

wsl.exe -d $Distro -- bash -lc "cd ~/$InstallDir && ./scripts/run.sh"
if ($LASTEXITCODE -ne 0) {
    throw "Secure RTV exited with code $LASTEXITCODE."
}
