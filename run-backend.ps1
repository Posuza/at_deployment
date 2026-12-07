param([Parameter(Mandatory=$true)][string]$InstallRoot, [Parameter(Mandatory=$true)][int]$Port)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $InstallRoot 'backend')
$python = Join-Path $InstallRoot 'backend\.venv\Scripts\python.exe'
& $python -m uvicorn app.main:app --host 127.0.0.1 --port $Port --no-use-colors
exit $LASTEXITCODE
