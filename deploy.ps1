#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun, [switch]$Status)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$configPath = Join-Path $here 'deploy.config.json'
$secretsPath = Join-Path $here 'deploy.secrets.json'
$config = Get-Content $configPath -Raw | ConvertFrom-Json
$sourceRoot = Split-Path $here -Parent
$installRoot = [IO.Path]::GetFullPath($config.InstallRoot)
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
$runnerNames = @('run-backend.ps1','run-worker.ps1','run-caddy.ps1')
$runningBefore = @()
$createdServices = @()
$swapStarted = $false
if ($Status) {
    Get-Service -Name @($config.BackendService,$config.WorkerService,$config.CaddyService) -ErrorAction SilentlyContinue
    foreach ($url in @("http://127.0.0.1:$($config.BackendPort)/health","http://127.0.0.1:$($config.ListenPort)/api/health","http://127.0.0.1:$($config.ListenPort)/")) {
        try { Write-Host "$url : $((Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5).StatusCode)" }
        catch { Write-Warning "$url : unavailable" }
    }
    return
}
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
    & robocopy.exe $source $destination /E /NFL /NDL /NJH /NJS /NP /XD .git .venv node_modules dist __pycache__ uploads exports /XF .env .env.* *.pyc *.db *.sqlite *.sqlite3 *.db-wal *.db-shm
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
    $script:createdServices += $name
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

if ([int]$config.BackendPort -eq [int]$config.ListenPort) { throw 'BackendPort and ListenPort must differ' }
if ($config.PublicOrigin -and ($config.PublicOrigin -notmatch '^https?://[^/]+$' -or $config.PublicOrigin -match 'localhost|127\.0\.0\.1')) {
    throw 'PublicOrigin must be a browser reachable server origin without a trailing slash'
}
if ($config.GitSync) {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'Git is required when GitSync is enabled' }
}
if (-not $config.GitSync) {
    Assert-Path $backendSource 'Backend source'
    Assert-Path $frontendSource 'Frontend source'
    Assert-Path (Join-Path $backendSource 'requirements.txt') 'Python requirements'
    Assert-Path (Join-Path $frontendSource 'package-lock.json') 'npm lockfile'
}
if (-not $DryRun) {
    Assert-Path $secretsPath 'Deployment secrets'
    Assert-Path $config.CaddyExe 'Caddy executable'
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
Write-Host "Public origin: $(if ($config.PublicOrigin) { $config.PublicOrigin } else { 'chosen on the Windows server during deployment' })"
Write-Host "API: 127.0.0.1:$($config.BackendPort); Caddy: :$($config.ListenPort)"
Write-Host 'Database: external MySQL service (connection read from deploy.secrets.json)'
if ($DryRun) {
    if ($config.GitSync) {
        Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
        Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
    }
    Write-Host 'Dry run completed; no files, services, or database were changed.'
    exit 0
}

if (-not $config.PublicOrigin) {
    $serverHostName = [System.Net.Dns]::GetHostName()
    $suggestedOrigin = "http://${serverHostName}:$($config.ListenPort)"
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
if ($config.GitSync) {
    Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
    Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
}
Assert-Path (Join-Path $backendSource 'requirements.txt') 'Python requirements'
Assert-Path (Join-Path $frontendSource 'package-lock.json') 'npm lockfile'

New-Item -ItemType Directory -Path $installRoot, (Join-Path $installRoot 'uploads'), (Join-Path $installRoot 'exports'), $staging, $backup -Force | Out-Null
Copy-Source $backendSource $backendStage
Copy-Source $frontendSource $frontendStage

$envLines = @(
    'APP_ENV=production',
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
    admin off
}
:$($config.ListenPort) {
    encode gzip
    handle /api/* {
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
& $config.CaddyExe validate --config $candidateCaddy --adapter caddyfile
Assert-Exit 'Validate Caddy configuration'

$services = @([string]$config.CaddyService, [string]$config.WorkerService, [string]$config.BackendService)
try {
    if (Test-Path $caddyfile) { $oldCaddyfile = Get-Content $caddyfile -Raw }
    foreach ($runner in $runnerNames) {
        $path = Join-Path $installRoot $runner
        if (Test-Path $path) { Copy-Item $path (Join-Path $backup $runner) -ErrorAction Stop }
    }
    $runningBefore = @($services | Where-Object { (Get-Service -Name $_ -ErrorAction SilentlyContinue).Status -eq 'Running' })
    $swapStarted = $true
    foreach ($name in $services) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($service -and $service.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction Stop }
    }
    if (Test-Path $backend) { Move-Item $backend (Join-Path $backup 'backend') }
    Move-Item $backendStage $backend; $backendMoved = $true
    if (Test-Path $frontend) { Move-Item $frontend (Join-Path $backup 'frontend') }
    Move-Item $frontendStage $frontend; $frontendMoved = $true
    # Python virtual environments are not portable; rebuild at their final path.
    Remove-Item (Join-Path $backend '.venv') -Recurse -Force
    Push-Location $backend
    try {
        & $pythonExe -m venv .venv; Assert-Exit 'Create final Python environment'
        & (Join-Path $backend '.venv\Scripts\python.exe') -m pip install -r requirements.txt
        Assert-Exit 'Install final backend dependencies'
    } finally { Pop-Location }
    # FastAPI mounts backend/uploads. Preserve existing files, then link to persistent storage.
    $persistentUploads = Join-Path $installRoot 'uploads'
    $previousUploads = Join-Path $backup 'backend\uploads'
    if (Test-Path $previousUploads) {
        & robocopy.exe $previousUploads $persistentUploads /E /XC /XN /XO /XJ /NFL /NDL /NJH /NJS /NP
        if ($LASTEXITCODE -gt 7) { throw 'Preserve previous uploads failed' }
    }
    New-Item -ItemType Junction -Path (Join-Path $backend 'uploads') -Target $persistentUploads | Out-Null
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
    Ensure-Service ([string]$config.BackendService) (Join-Path $installRoot 'run-backend.ps1') "-InstallRoot `"$installRoot`" -Port $($config.BackendPort)"
    Ensure-Service ([string]$config.WorkerService) (Join-Path $installRoot 'run-worker.ps1') "-InstallRoot `"$installRoot`""
    Ensure-Service ([string]$config.CaddyService) (Join-Path $installRoot 'run-caddy.ps1') "-InstallRoot `"$installRoot`" -CaddyExe `"$($config.CaddyExe)`""
    Start-Service -Name $config.BackendService
    Wait-Health "http://127.0.0.1:$($config.BackendPort)/health"
    Start-Service -Name $config.WorkerService
    if ((Get-Service -Name $config.WorkerService).Status -ne 'Running') { throw 'Report worker did not start' }
    Start-Service -Name $config.CaddyService
    Wait-Health "http://127.0.0.1:$($config.ListenPort)/api/health"
    Wait-Health "http://127.0.0.1:$($config.ListenPort)/"
    Write-Host "Deployment healthy at $($config.PublicOrigin)" -ForegroundColor Green
    Write-Host "Backup: $backup"
} catch {
    $failure = $_
    if (-not $swapStarted) { throw $failure }
    foreach ($name in $services) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($service -and $service.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction SilentlyContinue }
    }
    if ($backendMoved) {
        $uploadLink = Get-Item (Join-Path $backend 'uploads') -Force -ErrorAction SilentlyContinue
        if ($uploadLink -and ($uploadLink.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            [IO.Directory]::Delete($uploadLink.FullName)
        }
        Remove-Item $backend -Recurse -Force -ErrorAction Stop
    }
    if ($frontendMoved) { Remove-Item $frontend -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path (Join-Path $backup 'backend')) { Move-Item (Join-Path $backup 'backend') $backend }
    if (Test-Path (Join-Path $backup 'frontend')) { Move-Item (Join-Path $backup 'frontend') $frontend }
    if ($null -ne $oldCaddyfile) { Write-Utf8 $caddyfile $oldCaddyfile }
    elseif (Test-Path $caddyfile) { Remove-Item $caddyfile -Force }
    foreach ($runner in $runnerNames) {
        $saved = Join-Path $backup $runner
        $target = Join-Path $installRoot $runner
        if (Test-Path $saved) { Copy-Item $saved $target -Force }
        elseif (Test-Path $target) { Remove-Item $target -Force }
    }
    foreach ($name in $createdServices) {
        & sc.exe delete $name | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "Could not remove newly created service $name" }
    }
    foreach ($name in @([string]$config.BackendService, [string]$config.WorkerService, [string]$config.CaddyService)) {
        if ($runningBefore -contains $name) { Start-Service -Name $name -ErrorAction SilentlyContinue }
    }
    throw $failure
} finally {
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue }
}
