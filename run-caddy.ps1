param([Parameter(Mandatory=$true)][string]$InstallRoot, [Parameter(Mandatory=$true)][string]$CaddyExe)
$ErrorActionPreference = 'Stop'
Set-Location $InstallRoot
& $CaddyExe run --config (Join-Path $InstallRoot 'Caddyfile') --adapter caddyfile
exit $LASTEXITCODE
