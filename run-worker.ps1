param([Parameter(Mandatory=$true)][string]$InstallRoot)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $InstallRoot 'backend')
$python = Join-Path $InstallRoot 'backend\.venv\Scripts\python.exe'
& $python -m app.workers.patrol_report_export_worker
exit $LASTEXITCODE
