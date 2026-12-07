#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$configPath = Join-Path $here 'deploy.config.json'
$secretsPath = Join-Path $here 'deploy.secrets.json'
$config = Get-Content $configPath -Raw | ConvertFrom-Json
$sourceRoot = Split-Path $here -Parent
$installRoot = [IO.Path]::GetFullPath($config.InstallRoot)
$environmentName = ([string]$config.Environment).Trim().ToLowerInvariant()
if ($environmentName -notin @('production', 'development')) { throw 'Environment must be production or development' }
$servicePrefix = if ($environmentName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
$backendService = "$servicePrefix-backend"
$workerService = "$servicePrefix-report-worker"
$caddyService = "$servicePrefix-caddy"
$caddyExe = Join-Path $installRoot 'caddy\caddy.exe'
$mediaStorage = [IO.Path]::GetFullPath([string]$config.MediaStoragePath).TrimEnd('\')
$uploadsAlias = Join-Path $installRoot 'uploads'
$backendSource = Join-Path $sourceRoot 'backend'
$frontendSource = Join-Path $sourceRoot 'frontend'
$backend = Join-Path $installRoot 'backend'
$frontend = Join-Path $installRoot 'frontend'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$staging = Join-Path $installRoot "staging-$stamp"
$backup = Join-Path $installRoot "backup-$stamp"
$backendStage = Join-Path $staging 'backend'
$frontendStage = Join-Path $staging 'frontend'
$caddyfile = Join-Path $installRoot 'Caddyfile'
$oldCaddyfile = $null
$backendMoved = $false
$frontendMoved = $false

function Assert-Path([string]$path, [string]$label) {
    if (-not (Test-Path $path)) { throw "$label not found: $path" }
}
function Assert-Exit([string]$label) {
    if ($LASTEXITCODE -ne 0) { throw "$label failed (exit $LASTEXITCODE)" }
}
function Copy-Source([string]$source, [string]$destination) {
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    & robocopy.exe $source $destination /E /NFL /NDL /NJH /NJS /NP /XJ /XD .git .venv node_modules dist __pycache__ uploads at_image exports /XF .env .env.* *.pyc *.db *.sqlite *.sqlite3 *.db-wal *.db-shm
    if ($LASTEXITCODE -gt 7) { throw "Could not copy $source (robocopy exit $LASTEXITCODE)" }
}
function Dotenv-Line([string]$key, [string]$value) {
    if ($value -match "[`r`n]") { throw "$key contains a newline" }
    return "$key=`"$($value.Replace('\','\\').Replace('"','\"'))`""
}
function Write-Utf8([string]$path, [string]$value) {
    [IO.File]::WriteAllText($path, $value, (New-Object System.Text.UTF8Encoding($false)))
}
function Sync-Repository([string]$url, [string]$branch, [string]$destination) {
    if (Test-Path $destination) {
        if (-not (Test-Path (Join-Path $destination '.git'))) { throw "Existing source is not a Git checkout: $destination" }
        $currentUrl = (& git -C $destination remote get-url origin).Trim()
        Assert-Exit "Read Git remote at $destination"
        if ($currentUrl -ne $url) { throw "Git remote mismatch at $destination (expected $url)" }
        if ($DryRun) { Write-Host "Would fetch and fast-forward $destination from $url ($branch)"; return }
        $dirty = & git -C $destination status --porcelain
        Assert-Exit "Check Git status at $destination"
        if ($dirty) { throw "Uncommitted changes in $destination; commit or use a clean checkout before deployment" }
        $currentBranch = (& git -C $destination branch --show-current).Trim()
        Assert-Exit "Read Git branch at $destination"
        if ($currentBranch -ne $branch) { throw "Expected branch $branch at $destination, found $currentBranch" }
        & git -C $destination fetch origin $branch; Assert-Exit "Fetch $url"
        & git -C $destination merge --ff-only "origin/$branch"; Assert-Exit "Fast-forward $destination"
    } else {
        if ($DryRun) { Write-Host "Would clone $url ($branch) into $destination"; return }
        New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
        & git clone --branch $branch --single-branch $url $destination
        Assert-Exit "Clone $url"
    }
}
function Ensure-Service([string]$name, [string]$script, [string]$arguments) {
    if (Get-Service -Name $name -ErrorAction SilentlyContinue) { return }
    $powerShell = (Get-Command powershell.exe -ErrorAction Stop).Source
    $parameters = "-NoProfile -ExecutionPolicy Bypass -File `"$script`" $arguments"
    & servy-cli install --name="$name" --path="$powerShell" --params="$parameters"
    Assert-Exit "Install service $name"
    if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { throw "Service $name was not registered" }
}
function Initialize-MediaStorage {
    if ($mediaStorage -eq $uploadsAlias -or $mediaStorage.StartsWith($uploadsAlias + '\', [StringComparison]::OrdinalIgnoreCase) -or $uploadsAlias.StartsWith($mediaStorage + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'MediaStoragePath must be separate from the uploads alias'
    }
    foreach ($reserved in @($backend, $frontend, (Join-Path $installRoot 'exports'), (Join-Path $installRoot 'caddy'))) {
        if ($mediaStorage -eq $reserved -or $mediaStorage.StartsWith($reserved + '\', [StringComparison]::OrdinalIgnoreCase)) { throw "MediaStoragePath overlaps $reserved" }
    }
    $existing = Get-Item -LiteralPath $uploadsAlias -Force -ErrorAction SilentlyContinue
    if ($existing -and ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $target = [string](@($existing.Target)[0])
        if (-not $target -or [IO.Path]::GetFullPath($target).TrimEnd('\') -ne $mediaStorage) { throw 'Existing uploads junction points to a different directory; inspect manually' }
        Assert-Path $mediaStorage 'Persistent image storage'
        return
    }
    if ($existing -and -not $existing.PSIsContainer) { throw 'Uploads path is not a directory' }
    if ($existing) {
        if (Test-Path -LiteralPath $mediaStorage) { throw 'Both uploads and at_image exist; reconcile existing files manually before deployment' }
        New-Item -ItemType Directory -Path (Split-Path $mediaStorage -Parent) -Force | Out-Null
        # Same-volume rename only; never copy/delete attendance images automatically.
        if ([IO.Path]::GetPathRoot($uploadsAlias) -ne [IO.Path]::GetPathRoot($mediaStorage)) { throw 'Existing uploads migration across drives requires manual copy and verification' }
        [IO.Directory]::Move($uploadsAlias, $mediaStorage)
        try { New-Item -ItemType Junction -Path $uploadsAlias -Target $mediaStorage -ErrorAction Stop | Out-Null }
        catch { if (-not (Test-Path -LiteralPath $uploadsAlias)) { [IO.Directory]::Move($mediaStorage, $uploadsAlias) }; throw }
    } else {
        New-Item -ItemType Directory -Path $mediaStorage -Force | Out-Null
        New-Item -ItemType Junction -Path $uploadsAlias -Target $mediaStorage -ErrorAction Stop | Out-Null
    }
}
function Wait-Health([string]$url) {
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 2
            if ($response.StatusCode -eq 200) { return }
        } catch { }
        Start-Sleep -Seconds 1
    }
    throw "Health check failed: $url"
}

$ports = @([int]$config.BackendPort, [int]$config.CaddyPort, [int]$config.CaddyAdminPort)
if (@($ports | Where-Object { $_ -lt 1 -or $_ -gt 65535 }).Count -gt 0 -or @($ports | Select-Object -Unique).Count -ne 3) { throw 'BackendPort, CaddyPort and CaddyAdminPort must be valid and distinct' }
if ($config.ApiPrefix -ne '/api') { throw 'Attendance backend requires ApiPrefix /api' }
if ($config.PublicOrigin -and ($config.PublicOrigin -notmatch '^https?://[^/]+$' -or $config.PublicOrigin -match 'localhost|127\.0\.0\.1')) {
    throw 'PublicOrigin must be a browser reachable server origin without a trailing slash'
}
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'Git is required' }
if (-not $DryRun) {
    Assert-Path $secretsPath 'Deployment secrets'
    if (-not (Get-Command servy-cli -ErrorAction SilentlyContinue)) { throw 'servy-cli is required' }
    $pythonCommand = Get-Command python -ErrorAction SilentlyContinue
    $npmCommand = Get-Command npm.cmd -ErrorAction SilentlyContinue
    if (-not $pythonCommand) { throw 'Python is required' }
    if (-not $npmCommand) { throw 'npm is required' }
    $pythonExe = $pythonCommand.Source
    $npmExe = $npmCommand.Source
}

Write-Host "Source: $sourceRoot"
Write-Host "Install: $installRoot"
Write-Host "Image storage: $mediaStorage (via $uploadsAlias)"
Write-Host "Public origin: $(if ($config.PublicOrigin) { $config.PublicOrigin } else { 'chosen on the Windows server during deployment' })"
Write-Host "API: 127.0.0.1:$($config.BackendPort); Caddy: :$($config.CaddyPort); Admin: 127.0.0.1:$($config.CaddyAdminPort)"
Write-Host 'Database: external MySQL service (connection read from deploy.secrets.json)'
if ($DryRun) {
    Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
    Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
    Write-Host 'Dry run completed; no files, services, or database were changed.'
    exit 0
}

if (-not $config.PublicOrigin) {
    $serverHostName = [System.Net.Dns]::GetHostName()
    $suggestedOrigin = "http://${serverHostName}:$($config.CaddyPort)"
    $enteredOrigin = Read-Host "Public URL that users open [$suggestedOrigin]"
    $config.PublicOrigin = if ($enteredOrigin.Trim()) { $enteredOrigin.Trim().TrimEnd('/') } else { $suggestedOrigin }
}
if ($config.PublicOrigin -notmatch '^https?://[^/]+$' -or $config.PublicOrigin -match 'localhost|127\.0\.0\.1') {
    throw 'PublicOrigin must be a browser reachable server origin without a trailing slash'
}

$secrets = Get-Content $secretsPath -Raw | ConvertFrom-Json
if ([string]$secrets.JwtSecretKey -match '^REPLACE_' -or ([string]$secrets.JwtSecretKey).Length -lt 32) { throw 'Set a unique JwtSecretKey of at least 32 characters' }
if ([string]$secrets.ReportExportQueueKey -match '^REPLACE_' -or ([string]$secrets.ReportExportQueueKey).Length -lt 16) { throw 'Set a unique ReportExportQueueKey of at least 16 characters' }
if (-not $secrets.db -or [string]$secrets.db.host -match '^REPLACE_|^$' -or [string]$secrets.db.name -match '^REPLACE_|^$' -or [string]$secrets.db.user -match '^REPLACE_|^$' -or [string]$secrets.db.password -match '^REPLACE_|^$' -or [int]$secrets.db.port -lt 1) {
    throw 'Set db.host, db.port, db.name, db.user, and db.password in deploy.secrets.json'
}
Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
Assert-Path (Join-Path $backendSource 'requirements.txt') 'Python requirements'
Assert-Path (Join-Path $frontendSource 'package-lock.json') 'npm lockfile'

New-Item -ItemType Directory -Path $installRoot, (Join-Path $installRoot 'caddy'), (Join-Path $installRoot 'exports'), $staging, $backup -Force | Out-Null
if (-not (Test-Path $caddyExe)) {
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Automatic Caddy download requires 64-bit Windows' }
    Invoke-WebRequest -Uri 'https://caddyserver.com/api/download?os=windows&arch=amd64' -OutFile $caddyExe -UseBasicParsing
}
& $caddyExe version
Assert-Exit 'Validate Caddy executable'
Copy-Source $backendSource $backendStage
Copy-Source $frontendSource $frontendStage

$envLines = @(
    "APP_ENV=$environmentName",
    'APP_HOST=127.0.0.1',
    "APP_PORT=$($config.BackendPort)",
    'DB_DRIVER=mysql',
    'DB_ENGINE=mysql',
    (Dotenv-Line 'DB_HOST' ([string]$secrets.db.host)),
    "DB_PORT=$([int]$secrets.db.port)",
    (Dotenv-Line 'DB_NAME' ([string]$secrets.db.name)),
    (Dotenv-Line 'DB_USER' ([string]$secrets.db.user)),
    (Dotenv-Line 'DB_PASSWORD' ([string]$secrets.db.password)),
    (Dotenv-Line 'FRONTEND_ORIGIN' ([string]$config.PublicOrigin)),
    (Dotenv-Line 'FRONTEND_URL' ([string]$config.PublicOrigin)),
    (Dotenv-Line 'JWT_SECRET_KEY' ([string]$secrets.JwtSecretKey)),
    (Dotenv-Line 'SMTP_HOST' ([string]$secrets.SmtpHost)),
    "SMTP_PORT=$([int]$secrets.SmtpPort)",
    (Dotenv-Line 'SMTP_USER' ([string]$secrets.SmtpUser)),
    (Dotenv-Line 'SMTP_PASS' ([string]$secrets.SmtpPassword)),
    (Dotenv-Line 'EMAIL_FROM' ([string]$secrets.EmailFrom)),
    (Dotenv-Line 'REPORT_EXPORT_ROOT' (Join-Path $installRoot 'exports')),
    (Dotenv-Line 'REPORT_EXPORT_QUEUE_KEY' ([string]$secrets.ReportExportQueueKey))
)
Write-Utf8 (Join-Path $backendStage '.env') ($envLines -join "`n")
Write-Utf8 (Join-Path $frontendStage '.env.production') "VITE_API_BASE_URL=same-origin`n"

Push-Location $backendStage
try {
    & $pythonExe -m venv .venv; Assert-Exit 'Create Python environment'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -m pip install -r requirements.txt; Assert-Exit 'Install backend dependencies'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from app.core.config import settings; assert settings.DB_DRIVER == 'mysql'; print('MySQL configuration accepted')"
    Assert-Exit 'Validate backend MySQL configuration'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from sqlalchemy import text; from app.core.database import engine; connection=engine.connect(); print(connection.execute(text('SELECT 1')).scalar()); connection.close()"
    Assert-Exit 'Connect to MySQL service'
} finally { Pop-Location }
Push-Location $frontendStage
try {
    & $npmExe ci; Assert-Exit 'Install frontend dependencies'
    $previousApiBase = [Environment]::GetEnvironmentVariable('VITE_API_BASE_URL', 'Process')
    $env:VITE_API_BASE_URL = 'same-origin'
    try { & $npmExe run build; Assert-Exit 'Build frontend' }
    finally {
        if ($null -eq $previousApiBase) { Remove-Item Env:VITE_API_BASE_URL -ErrorAction SilentlyContinue }
        else { $env:VITE_API_BASE_URL = $previousApiBase }
    }
} finally { Pop-Location }

$newCaddy = @"
{
    admin 127.0.0.1:$($config.CaddyAdminPort)
}
:$($config.CaddyPort) {
    encode gzip
    handle $($config.ApiPrefix)/* {
        reverse_proxy 127.0.0.1:$($config.BackendPort)
    }
    handle /uploads/* {
        reverse_proxy 127.0.0.1:$($config.BackendPort)
    }
    handle /health {
        reverse_proxy 127.0.0.1:$($config.BackendPort)
    }
    handle {
        root * "$frontend\dist"
        try_files {path} /index.html
        file_server
    }
}
"@
$candidateCaddy = Join-Path $staging 'Caddyfile'
Write-Utf8 $candidateCaddy $newCaddy
& $caddyExe validate --config $candidateCaddy --adapter caddyfile
Assert-Exit 'Validate Caddy configuration'

$services = @([string]$caddyService, [string]$workerService, [string]$backendService)
try {
    if (Test-Path $caddyfile) { $oldCaddyfile = Get-Content $caddyfile -Raw }
    foreach ($name in $services) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($service -and $service.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction Stop }
    }
    $legacyUploads = Join-Path $backend 'uploads'
    if ((Test-Path $legacyUploads) -and @(Get-ChildItem -LiteralPath $legacyUploads -Force).Count -gt 0) { throw 'Legacy backend/uploads contains files; reconcile them into persistent storage before deployment' }
    Initialize-MediaStorage
    if (Test-Path $backend) { Move-Item $backend (Join-Path $backup 'backend') }
    Move-Item $backendStage $backend; $backendMoved = $true
    if (Test-Path $frontend) { Move-Item $frontend (Join-Path $backup 'frontend') }
    Move-Item $frontendStage $frontend; $frontendMoved = $true
    Write-Utf8 $caddyfile $newCaddy
    # Servy runners are generated in the install directory, as in the reference deployer.
    Write-Utf8 (Join-Path $installRoot 'run-backend.ps1') @'
param([Parameter(Mandatory=$true)][string]$InstallRoot, [Parameter(Mandatory=$true)][int]$Port)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $InstallRoot 'backend')
$python = Join-Path $InstallRoot 'backend\.venv\Scripts\python.exe'
& $python -m uvicorn app.main:app --host 127.0.0.1 --port $Port --no-use-colors
exit $LASTEXITCODE
'@
    Write-Utf8 (Join-Path $installRoot 'run-worker.ps1') @'
param([Parameter(Mandatory=$true)][string]$InstallRoot)
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $InstallRoot 'backend')
$python = Join-Path $InstallRoot 'backend\.venv\Scripts\python.exe'
& $python -m app.workers.patrol_report_export_worker
exit $LASTEXITCODE
'@
    Write-Utf8 (Join-Path $installRoot 'run-caddy.ps1') @'
param([Parameter(Mandatory=$true)][string]$InstallRoot, [Parameter(Mandatory=$true)][string]$CaddyExe)
$ErrorActionPreference = 'Stop'
Set-Location $InstallRoot
& $CaddyExe run --config (Join-Path $InstallRoot 'Caddyfile') --adapter caddyfile
exit $LASTEXITCODE
'@
    Ensure-Service ([string]$backendService) (Join-Path $installRoot 'run-backend.ps1') "-InstallRoot `"$installRoot`" -Port $($config.BackendPort)"
    Ensure-Service ([string]$workerService) (Join-Path $installRoot 'run-worker.ps1') "-InstallRoot `"$installRoot`""
    Ensure-Service ([string]$caddyService) (Join-Path $installRoot 'run-caddy.ps1') "-InstallRoot `"$installRoot`" -CaddyExe `"$($caddyExe)`""
    Start-Service -Name $backendService
    Wait-Health "http://127.0.0.1:$($config.BackendPort)/health"
    Start-Service -Name $workerService
    if ((Get-Service -Name $workerService).Status -ne 'Running') { throw 'Report worker did not start' }
    Start-Service -Name $caddyService
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)$($config.ApiPrefix)/health"
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)/"
    Write-Host "Deployment healthy at $($config.PublicOrigin)" -ForegroundColor Green
    Write-Host "Backup: $backup"
} catch {
    $failure = $_
    foreach ($name in $services) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($service -and $service.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction SilentlyContinue }
    }
    if ($backendMoved) { Remove-Item $backend -Recurse -Force -ErrorAction SilentlyContinue }
    if ($frontendMoved) { Remove-Item $frontend -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path (Join-Path $backup 'backend')) { Move-Item (Join-Path $backup 'backend') $backend }
    if (Test-Path (Join-Path $backup 'frontend')) { Move-Item (Join-Path $backup 'frontend') $frontend }
    if ($null -ne $oldCaddyfile) { Write-Utf8 $caddyfile $oldCaddyfile }
    elseif (Test-Path $caddyfile) { Remove-Item $caddyfile -Force }
    foreach ($name in @([string]$backendService, [string]$workerService, [string]$caddyService)) {
        if (Get-Service -Name $name -ErrorAction SilentlyContinue) { Start-Service -Name $name -ErrorAction SilentlyContinue }
    }
    throw $failure
} finally {
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue }
}
