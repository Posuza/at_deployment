#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun, [switch]$Status, [switch]$Configure, [switch]$ConfigureSecrets, [switch]$NonInteractive,
    [ValidateSet('production','development')][string]$Environment = 'production',
    [ValidateSet('Deploy','Frontend','Backend','Worker','Caddy')][string]$Mode = 'Deploy')

$ErrorActionPreference = 'Stop'
# Service modes never execute deployment or read deployment credentials.
if ($Mode -ne 'Deploy') {
    $runtime = Get-Content (Join-Path $PSScriptRoot 'runtime.config.json') -Raw | ConvertFrom-Json
    $InstallRoot = $PSScriptRoot
    $NodeExe = [string]$runtime.NodeExe
    $CaddyExe = Join-Path $InstallRoot 'caddy\caddy.exe'
    switch ($Mode) {
    Frontend {
        $Port = [int]$runtime.FrontendPort
        $ErrorActionPreference = 'Stop'
        Set-Location (Join-Path $InstallRoot 'frontend')
        $logs = Join-Path $InstallRoot 'logs\frontend'
        New-Item -ItemType Directory -Path $logs -Force | Out-Null
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $process = Start-Process -FilePath $NodeExe -ArgumentList @('serve-frontend.cjs', "$Port") -WorkingDirectory (Get-Location).Path -RedirectStandardOutput (Join-Path $logs "stdout-$stamp.log") -RedirectStandardError (Join-Path $logs "stderr-$stamp.log") -NoNewWindow -PassThru -Wait
        exit $process.ExitCode
    }
    Backend {
        $Port = [int]$runtime.BackendPort
        $ErrorActionPreference = 'Stop'
        Set-Location (Join-Path $InstallRoot 'backend')
        $python = Join-Path $InstallRoot 'backend\.venv\Scripts\python.exe'
        & $python -m uvicorn app.main:app --host 127.0.0.1 --port $Port --no-use-colors
        exit $LASTEXITCODE
    }
    Worker {
        $ErrorActionPreference = 'Stop'
        Set-Location (Join-Path $InstallRoot 'backend')
        $python = Join-Path $InstallRoot 'backend\.venv\Scripts\python.exe'
        & $python -m app.workers.patrol_report_export_worker
        exit $LASTEXITCODE
    }
    Caddy {
        $ErrorActionPreference = 'Stop'
        Set-Location $InstallRoot
        & $CaddyExe run --config (Join-Path $InstallRoot 'Caddyfile') --adapter caddyfile
        exit $LASTEXITCODE
    }
    }
    exit 1
}


function Read-Setting([string]$label, [string]$current, [switch]$Secret, [switch]$Required) {
    do {
        if ($Secret) {
            $hint = if ($current -and $current -notmatch '^REPLACE_') { 'saved; Enter keeps it' } else { 'not set' }
            $secure = Read-Host "$label [$hint]" -AsSecureString
            $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
            try { $value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr); $secure.Dispose() }
        } else {
            $value = (Read-Host "$label [$current]").Trim()
        }
        if (-not $value) { $value = $current }
        if (-not $Required -or ($value -and $value -notmatch '^REPLACE_')) { return $value }
        Write-Warning "$label is required."
    } while ($true)
}
function New-SecretKey {
    $bytes = New-Object byte[] 48
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes); return [Convert]::ToBase64String($bytes) } finally { $rng.Dispose() }
}
function Save-LocalJson($path, $value) {
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, ($value | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
    try { Move-Item -LiteralPath $tmp -Destination $path -Force }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
}
function Get-DefaultConfig([string]$envName) {
    $dev = $envName -eq 'development'
    $offset = if ($dev) { 1 } else { 0 }
    $root = if ($dev) { 'C:\ESS\Ess_TA_DEV' } else { 'C:\ESS\ess_ta' }
    $branch = if ($dev) { 'development' } else { 'main' }
    return [pscustomobject]@{
        Environment=$envName; FrontendRepo='https://github.com/Posuza/ESS_AT_FRONTEND.git'; FrontendBranch=$branch
        BackendRepo='https://github.com/Posuza/ESS_AT_BACKEND.git'; BackendBranch=$branch
        FrontendPort=(3212+$offset); BackendPort=(8212+$offset); CaddyPort=(9092+$offset); CaddyAdminPort=(2022+$offset)
        ApiPrefix='/api'; FrontendPublicUrl=$null; MediaStoragePath=(Join-Path $root 'at_image'); InstallRoot=$root
    }
}
function Assert-ConfigIsolation($candidate, [string]$envName) {
    $other = if ($envName -eq 'production') { 'development' } else { 'production' }
    $otherPath = Join-Path $PSScriptRoot "$other.config.json"
    $otherConfig = if (Test-Path $otherPath) { Get-Content $otherPath -Raw | ConvertFrom-Json } else { Get-DefaultConfig $other }
    foreach ($key in @('InstallRoot','MediaStoragePath')) {
        foreach ($otherKey in @('InstallRoot','MediaStoragePath')) {
            $a = [IO.Path]::GetFullPath([string]$candidate.$key).TrimEnd('\')
            $b = [IO.Path]::GetFullPath([string]$otherConfig.$otherKey).TrimEnd('\')
            if ($a -eq $b -or $a.StartsWith($b+'\',[StringComparison]::OrdinalIgnoreCase) -or $b.StartsWith($a+'\',[StringComparison]::OrdinalIgnoreCase)) { throw "Environment paths overlap: $key / $otherKey" }
        }
    }
    $keys = @('FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')
    $ports = @($keys | ForEach-Object { [int]$candidate.$_ })
    $otherPorts = @($keys | ForEach-Object { [int]$otherConfig.$_ })
    if (@($ports | Select-Object -Unique).Count -ne 4 -or @($ports | Where-Object { $_ -lt 1 -or $_ -gt 65535 -or $otherPorts -contains $_ }).Count -gt 0) { throw 'Ports must be valid, distinct and separate from the other environment' }
}
function Edit-DeploymentConfig($cfg, [string]$path, [string]$envName) {
    Write-Host "Configure $envName (Enter keeps current values)" -ForegroundColor Cyan
    $oldRoot = [string]$cfg.InstallRoot
    $cfg.InstallRoot = Read-Setting 'Install root' $oldRoot -Required
    $defaultMedia = [string]$cfg.MediaStoragePath
    if ($cfg.InstallRoot -ne $oldRoot -and $defaultMedia -eq (Join-Path $oldRoot 'at_image')) { $defaultMedia = Join-Path $cfg.InstallRoot 'at_image' }
    $cfg.MediaStoragePath = Read-Setting 'Image storage' $defaultMedia -Required
    foreach ($key in @('FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')) { $cfg.$key = [int](Read-Setting $key ([string]$cfg.$key) -Required) }
    $origin = [string]$cfg.FrontendPublicUrl
    if (-not $origin -or $origin -match 'localhost|127\.0\.0\.1') { $origin = "http://$([System.Net.Dns]::GetHostName()):$($cfg.CaddyPort)" }
    $cfg.FrontendPublicUrl = (Read-Setting 'Public browser URL' $origin -Required).TrimEnd('/')
    if ($cfg.FrontendPublicUrl -notmatch '^https?://[^/]+
$configPath = Join-Path $here "$Environment.config.json"
$secretsPath = Join-Path $here 'deploy.secrets.json'
$config = if (Test-Path $configPath) { Get-Content $configPath -Raw | ConvertFrom-Json } else { Get-DefaultConfig $Environment }
if ($config.Environment -ne $Environment) { throw 'Configuration environment mismatch' }
$expectedBranch = if ($Environment -eq 'production') { 'main' } else { 'development' }
if ($config.FrontendBranch -ne $expectedBranch -or $config.BackendBranch -ne $expectedBranch) { throw "Both source branches must be $expectedBranch for $Environment" }
if (($DryRun -or $Status) -and ($Configure -or $ConfigureSecrets)) { throw 'Do not combine configuration changes with DryRun or Status' }
if ($NonInteractive -and ($Configure -or $ConfigureSecrets)) { throw 'Configuration requires interactive input' }
if ($Configure) { Edit-DeploymentConfig $config $configPath $Environment; return }
if ($ConfigureSecrets) { Initialize-DeploymentSecrets $secretsPath $Environment -Edit -NoPrompt:$NonInteractive; return }
if (-not ($DryRun -or $Status)) {
    if (-not (Test-Path $configPath) -or -not $config.FrontendPublicUrl -or $config.FrontendPublicUrl -match 'localhost|127\.0\.0\.1') {
        if ($NonInteractive) { throw 'Configure the public URL and environment first using -Configure' }
        Edit-DeploymentConfig $config $configPath $Environment
    }
    Assert-ConfigIsolation $config $Environment
    Initialize-DeploymentSecrets $secretsPath $Environment -NoPrompt:$NonInteractive
}
$sourceRoot = Split-Path $here -Parent
if ($Environment -eq 'development') { $sourceRoot = Join-Path $sourceRoot 'ess-ta-development-source' }
$installRoot = [IO.Path]::GetFullPath($config.InstallRoot)
if ([IO.Path]::GetFullPath($PSCommandPath) -eq (Join-Path $installRoot 'deploy.ps1')) { throw 'Run deployment from the source deployment directory' }
$environmentName = ([string]$config.Environment).Trim().ToLowerInvariant()
if ($environmentName -ne $Environment) { throw "Configuration environment does not match requested environment: $Environment" }
$servicePrefix = if ($environmentName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
$frontendService = "$servicePrefix-frontend"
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
    $script:createdServices += $name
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

$ports = @([int]$config.FrontendPort, [int]$config.BackendPort, [int]$config.CaddyPort, [int]$config.CaddyAdminPort)
if (@($ports | Where-Object { $_ -lt 1 -or $_ -gt 65535 }).Count -gt 0 -or @($ports | Select-Object -Unique).Count -ne 4) { throw 'FrontendPort, BackendPort, CaddyPort and CaddyAdminPort must be valid and distinct' }
if ($Status) {
    Get-Service -Name @($frontendService,$backendService,$workerService,$caddyService) -ErrorAction SilentlyContinue
    foreach ($url in @("http://127.0.0.1:$($config.FrontendPort)/", "http://127.0.0.1:$($config.BackendPort)/health", "http://127.0.0.1:$($config.CaddyPort)/api/health", "http://127.0.0.1:$($config.CaddyPort)/", "http://127.0.0.1:$($config.CaddyAdminPort)/config/")) {
        try { Write-Host "$url : $((Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5).StatusCode)" } catch { Write-Warning "$url : unavailable" }
    }
    return
}
if ($config.ApiPrefix -ne '/api') { throw 'Attendance backend requires ApiPrefix /api' }
if (-not $DryRun -and $config.FrontendPublicUrl -and ($config.FrontendPublicUrl -notmatch '^https?://[^/]+$' -or $config.FrontendPublicUrl -match 'localhost|127\.0\.0\.1')) {
    throw 'FrontendPublicUrl must be a browser reachable server origin without a trailing slash'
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
    $nodeExe = (Get-Command node.exe -ErrorAction Stop).Source
    $existingServices = @(Get-Service -Name @($frontendService,$backendService,$workerService,$caddyService) -ErrorAction SilentlyContinue)
    $legacyRunners = @('run-frontend.ps1','run-backend.ps1','run-worker.ps1','run-caddy.ps1')
    if ($existingServices.Count -gt 0 -and ((-not (Test-Path (Join-Path $installRoot 'runtime.config.json'))) -or @($legacyRunners | Where-Object { Test-Path (Join-Path $installRoot $_) }).Count -gt 0)) {
        throw 'Legacy service registrations detected. Back up data and unregister the old ESS TA services using Servy before switching to the unified installer. Do not delete application or image directories.'
    }

}

Write-Host "Source: $sourceRoot"
Write-Host "Install: $installRoot"
Write-Host "Image storage: $mediaStorage (via $uploadsAlias)"
Write-Host "Public origin: $(if ($config.FrontendPublicUrl) { $config.FrontendPublicUrl } else { 'chosen on the Windows server during deployment' })"
Write-Host "Frontend: 127.0.0.1:$($config.FrontendPort)"
Write-Host "API: 127.0.0.1:$($config.BackendPort); Caddy: :$($config.CaddyPort); Admin: 127.0.0.1:$($config.CaddyAdminPort)"
Write-Host 'Database: external MySQL service (connection read from deploy.secrets.json)'
if ($DryRun) {
    Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
    Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
    Write-Host 'Dry run completed; no files, services, or database were changed.'
    exit 0
}

if (-not $config.FrontendPublicUrl) {
    $serverHostName = [System.Net.Dns]::GetHostName()
    $suggestedOrigin = "http://${serverHostName}:$($config.CaddyPort)"
    $enteredOrigin = Read-Host "Public URL that users open [$suggestedOrigin]"
    $config.FrontendPublicUrl = if ($enteredOrigin.Trim()) { $enteredOrigin.Trim().TrimEnd('/') } else { $suggestedOrigin }
}
if ($config.FrontendPublicUrl -notmatch '^https?://[^/]+$' -or $config.FrontendPublicUrl -match 'localhost|127\.0\.0\.1') {
    throw 'FrontendPublicUrl must be a browser reachable server origin without a trailing slash'
}

$secretsDocument = Get-Content $secretsPath -Raw | ConvertFrom-Json
Assert-SecretIsolation $secretsDocument
if ($secretsDocument.PSObject.Properties['production'] -or $secretsDocument.PSObject.Properties['development']) {
    $section = $secretsDocument.PSObject.Properties[$Environment]
    if (-not $section -or -not $section.Value) { throw "Missing $Environment section in deploy.secrets.json" }
    $secrets = $section.Value
    if ($Environment -eq 'development' -and $secretsDocument.production -and $secretsDocument.production.db -and $secrets.db) {
        $prodDb = $secretsDocument.production.db
        if ([string]$prodDb.host -eq [string]$secrets.db.host -and [int]$prodDb.port -eq [int]$secrets.db.port -and [string]$prodDb.name -eq [string]$secrets.db.name) {
            throw 'Development and production cannot use the same configured database'
        }
        if ($secretsDocument.production.JwtSecretKey -eq $secrets.JwtSecretKey -or $secretsDocument.production.ReportExportQueueKey -eq $secrets.ReportExportQueueKey) {
            throw 'Development and production must use different signing and report queue keys'
        }
    }
} elseif ($Environment -eq 'production') {
    # Backward compatible with the original flat production credentials file.
    $secrets = $secretsDocument
} else {
    throw 'Development requires a development section in deploy.secrets.json; do not reuse flat production credentials'
}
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
    (Dotenv-Line 'FRONTEND_ORIGIN' ([string]$config.FrontendPublicUrl)),
    (Dotenv-Line 'FRONTEND_URL' ([string]$config.FrontendPublicUrl)),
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

Write-Utf8 (Join-Path $frontendStage 'serve-frontend.cjs') @'
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const root = fs.realpathSync(path.join(__dirname, 'dist'));
const port = Number(process.argv[2]);
const mime = {'.html':'text/html; charset=utf-8','.js':'text/javascript; charset=utf-8','.mjs':'text/javascript; charset=utf-8','.css':'text/css; charset=utf-8','.json':'application/json','.svg':'image/svg+xml','.png':'image/png','.jpg':'image/jpeg','.jpeg':'image/jpeg','.webp':'image/webp','.ico':'image/x-icon','.woff':'font/woff','.woff2':'font/woff2','.ttf':'font/ttf','.wasm':'application/wasm'};
http.createServer((req,res) => {
  if (!['GET','HEAD'].includes(req.method)) {res.writeHead(405); return res.end();}
  let pathname;
  try {pathname = decodeURIComponent(new URL(req.url,'http://localhost').pathname);} catch {res.writeHead(400); return res.end();}
  if (pathname.includes('\\') || pathname.includes('\0') || pathname.split('/').some(s=>s.startsWith('.') && s !== '')) {res.writeHead(403); return res.end();}
  let file = path.resolve(root, '.' + pathname);
  const inside = p => p === root || p.startsWith(root + path.sep);
  if (!inside(file)) {res.writeHead(403); return res.end();}
  try {if (!fs.statSync(file).isFile()) throw Error();} catch {
    if (path.extname(pathname) || pathname.startsWith('/assets/')) {res.writeHead(404); return res.end();}
    file = path.join(root,'index.html');
  }
  try {file = fs.realpathSync(file); if (!inside(file)) {res.writeHead(403); return res.end();} const st=fs.statSync(file); res.writeHead(200,{'Content-Type':mime[path.extname(file).toLowerCase()]||'application/octet-stream','Content-Length':st.size,'Cache-Control':'no-cache','X-Content-Type-Options':'nosniff'}); if(req.method==='HEAD') return res.end(); const stream=fs.createReadStream(file); stream.on('error',()=>res.destroy()); stream.pipe(res);} catch {res.writeHead(404);res.end();}
}).listen(port,'127.0.0.1',()=>console.log('ESS frontend listening on '+port));
'@
Assert-Path (Join-Path $frontendStage 'dist\index.html') 'Frontend build'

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
        reverse_proxy 127.0.0.1:$($config.FrontendPort)
    }
}
"@
$candidateCaddy = Join-Path $staging 'Caddyfile'
Write-Utf8 $candidateCaddy $newCaddy
& $caddyExe validate --config $candidateCaddy --adapter caddyfile
Assert-Exit 'Validate Caddy configuration'

$services = @([string]$caddyService, [string]$frontendService, [string]$workerService, [string]$backendService)
$runnerNames = @('deploy.ps1','runtime.config.json')
$runningBefore = @($services | Where-Object { (Get-Service -Name $_ -ErrorAction SilentlyContinue).Status -eq 'Running' })
$createdServices = @()
$swapStarted = $false
try {
    if (Test-Path $caddyfile) { $oldCaddyfile = Get-Content $caddyfile -Raw }
    foreach ($runner in $runnerNames) {
        $runnerPath = Join-Path $installRoot $runner
        if (Test-Path $runnerPath) { Copy-Item $runnerPath (Join-Path $backup $runner) }
    }
    $swapStarted = $true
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
    Remove-Item (Join-Path $backend '.venv') -Recurse -Force
    Push-Location $backend
    try {
        & $pythonExe -m venv .venv; Assert-Exit 'Create final Python environment'
        & (Join-Path $backend '.venv\Scripts\python.exe') -m pip install -r requirements.txt; Assert-Exit 'Install final backend dependencies'
    } finally { Pop-Location }
    Write-Utf8 $caddyfile $newCaddy
    # Install a stable copy of this one script; no source checkout is required at service startup.
    $installedScript = Join-Path $installRoot 'deploy.ps1'
    if ([IO.Path]::GetFullPath($PSCommandPath) -eq [IO.Path]::GetFullPath($installedScript)) { throw 'Run deployment from the source deployment directory, not the installed service script' }
    Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
    $runtimeConfig = @{ FrontendPort = [int]$config.FrontendPort; BackendPort = [int]$config.BackendPort; NodeExe = $nodeExe }
    Write-Utf8 (Join-Path $installRoot 'runtime.config.json') ($runtimeConfig | ConvertTo-Json)
    Ensure-Service $frontendService $installedScript '-Mode Frontend'
    Ensure-Service $backendService $installedScript '-Mode Backend'
    Ensure-Service $workerService $installedScript '-Mode Worker'
    Ensure-Service $caddyService $installedScript '-Mode Caddy'
    Start-Service -Name $backendService
    Wait-Health "http://127.0.0.1:$($config.BackendPort)/health"
    Start-Service -Name $workerService
    if ((Get-Service -Name $workerService).Status -ne 'Running') { throw 'Report worker did not start' }
    Start-Service -Name $frontendService
    Wait-Health "http://127.0.0.1:$($config.FrontendPort)/"
    Start-Service -Name $caddyService
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)$($config.ApiPrefix)/health"
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)/"
    Wait-Health "http://127.0.0.1:$($config.CaddyAdminPort)/config/"
    Write-Host "Deployment healthy at $($config.FrontendPublicUrl)" -ForegroundColor Green
    Write-Host "Backup: $backup"
} catch {
    $failure = $_
    if (-not $swapStarted) { throw $failure }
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
    foreach ($runner in $runnerNames) {
        $saved = Join-Path $backup $runner
        $target = Join-Path $installRoot $runner
        if (Test-Path $saved) { Copy-Item $saved $target -Force }
        elseif (Test-Path $target) { Remove-Item $target -Force }
    }
    foreach ($name in $createdServices) { & sc.exe delete $name | Out-Null }
    foreach ($name in @($backendService,$workerService,$frontendService,$caddyService)) {
        if ($runningBefore -contains $name) { Start-Service -Name $name -ErrorAction SilentlyContinue }
    }
    throw $failure
} finally {
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue }
}
 -or $cfg.FrontendPublicUrl -match 'localhost|127\.0\.0\.1') { throw 'Enter a browser reachable server origin (not localhost)' }
    Assert-ConfigIsolation $cfg $envName
    Save-LocalJson $path $cfg
    Write-Host "Configuration saved: $path" -ForegroundColor Green
}
function Assert-SecretIsolation($doc) {
    $p = $doc.production
    $d = $doc.development
    if ($p -and $d -and $p.db -and $d.db) {
        if ([string]$p.db.host -eq [string]$d.db.host -and [int]$p.db.port -eq [int]$d.db.port -and [string]$p.db.name -eq [string]$d.db.name) { throw 'Production and development cannot use the same configured database' }
        if (($p.JwtSecretKey -and $p.JwtSecretKey -notmatch '^REPLACE_' -and $p.JwtSecretKey -eq $d.JwtSecretKey) -or ($p.ReportExportQueueKey -and $p.ReportExportQueueKey -notmatch '^REPLACE_' -and $p.ReportExportQueueKey -eq $d.ReportExportQueueKey)) { throw 'Production and development must use different signing and queue keys' }
    }
}
function Initialize-DeploymentSecrets([string]$path, [string]$envName, [switch]$Edit, [switch]$NoPrompt) {
    $example = Get-Content (Join-Path $PSScriptRoot 'deploy.secrets.example.json') -Raw | ConvertFrom-Json
    $doc = if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json } else { [pscustomobject]@{} }
    $flat = $doc.PSObject.Properties['db'] -and -not $doc.PSObject.Properties['production'] -and -not $doc.PSObject.Properties['development']
    if ($flat) { $doc = [pscustomobject]@{production=$doc} }
    $property = $doc.PSObject.Properties[$envName]
    $section = if ($property -and $property.Value) { $property.Value } else { $null }
    $valid = $section -and $section.db -and ([string]$section.JwtSecretKey).Length -ge 32 -and ([string]$section.ReportExportQueueKey).Length -ge 16 -and $section.JwtSecretKey -notmatch '^REPLACE_' -and $section.ReportExportQueueKey -notmatch '^REPLACE_' -and [int]$section.db.port -ge 1 -and [int]$section.db.port -le 65535
    if ($valid) { foreach ($key in @('host','name','user','password')) { if (-not $section.db.$key -or $section.db.$key -match '^REPLACE_') { $valid = $false } } }
    if ($valid -and -not $Edit) { Assert-SecretIsolation $doc; return }
    if ($NoPrompt) { throw "Missing or incomplete $envName credentials in deploy.secrets.json; run with -ConfigureSecrets first" }
    if (-not $section) { $section = $example.PSObject.Properties[$envName].Value }
    if (-not $section.db) { $section | Add-Member -NotePropertyName db -NotePropertyValue $example.PSObject.Properties[$envName].Value.db -Force }
    Write-Host "Configure $envName database and secrets (Enter keeps saved values)" -ForegroundColor Cyan
    foreach ($key in @('host','port','name','user')) {
        $old = [string]$section.db.$key
        if ($old -match '^REPLACE_') { $old = '' }
        $section.db | Add-Member -NotePropertyName $key -NotePropertyValue (Read-Setting "Database $key" $old -Required) -Force
    }
    $section.db.port = [int]$section.db.port
    if ($section.db.port -lt 1 -or $section.db.port -gt 65535) { throw 'Invalid database port' }
    $section.db | Add-Member -NotePropertyName password -NotePropertyValue (Read-Setting 'Database password' ([string]$section.db.password) -Secret -Required) -Force
    foreach ($key in @('JwtSecretKey','ReportExportQueueKey')) {
        $minimum = if ($key -eq 'JwtSecretKey') { 32 } else { 16 }
        if (([string]$section.$key).Length -lt $minimum -or $section.$key -match '^REPLACE_') { $section | Add-Member -NotePropertyName $key -NotePropertyValue (New-SecretKey) -Force }
    }
    foreach ($key in @('SmtpHost','SmtpPort','SmtpUser','SmtpPassword','EmailFrom')) {
        $old = [string]$section.$key
        if ($old -match '^REPLACE_') { $old = '' }
        $v = if ($key -eq 'SmtpPassword') { Read-Setting $key $old -Secret } else { Read-Setting $key $old }
        if ($key -eq 'SmtpPort') { $v = [int]$v }
        $section | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
    }
    $doc | Add-Member -NotePropertyName $envName -NotePropertyValue $section -Force
    Assert-SecretIsolation $doc
    Save-LocalJson $path $doc
    Write-Host 'Secrets saved locally (values hidden).' -ForegroundColor Green
}
function Invoke-MenuChild([string]$envName, [string[]]$arguments) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Environment $envName @arguments
    if ($LASTEXITCODE -ne 0) { Write-Warning "Operation returned exit code $LASTEXITCODE" }
}
function Show-DeploymentMenu([string]$initialEnvironment) {
    $chosen = $initialEnvironment
    while ($true) {
        Write-Host ''
        Write-Host "ESS Attendance Deployment [$chosen]" -ForegroundColor Cyan
        Write-Host '1. Install / Update'
        Write-Host '2. Update configuration'
        Write-Host '3. Update database / secrets'
        Write-Host '4. Service status'
        Write-Host '5. Start services'
        Write-Host '6. Stop services'
        Write-Host '7. Restart services'
        Write-Host '8. Dry run'
        Write-Host '9. Switch environment'
        Write-Host 'Q. Exit'
        $choice = Read-Host 'Select option'
        try {
            switch ($choice) {
                '1' { Invoke-MenuChild $chosen @() }
                '2' { Invoke-MenuChild $chosen @('-Configure') }
                '3' { Invoke-MenuChild $chosen @('-ConfigureSecrets') }
                '4' { Invoke-MenuChild $chosen @('-Status') }
                '8' { Invoke-MenuChild $chosen @('-DryRun') }
                '9' { $chosen = if ($chosen -eq 'production') { 'development' } else { 'production' } }
                { $_ -in @('5','6','7') } {
                    $prefix = if ($chosen -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
                    $names = @("$prefix-backend","$prefix-report-worker","$prefix-frontend","$prefix-caddy")
                    foreach ($name in $names) { if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { throw "Service not installed: $name" } }
                    if ($choice -in @('6','7')) { for ($i=$names.Count-1; $i -ge 0; $i--) { Stop-Service -Name $names[$i] -ErrorAction Stop } }
                    if ($choice -in @('5','7')) { foreach ($name in $names) { Start-Service -Name $name -ErrorAction Stop } }
                }
                'q' { return }
                default { Write-Warning 'Invalid option' }
            }
        } catch { Write-Warning $_.Exception.Message }
    }
}
if (-not $PSBoundParameters.ContainsKey('Environment') -and -not ($DryRun -or $Status -or $Configure -or $ConfigureSecrets -or $NonInteractive)) {
    $selection = Read-Host 'Environment: 1. Production  2. Development [2]'
    if ($selection -notin @('','1','2')) { throw 'Select 1 or 2' }
    Show-DeploymentMenu $(if ($selection -eq '1') { 'production' } else { 'development' })
    return
}

$here = $PSScriptRoot
$configPath = Join-Path $here "$Environment.config.json"
$secretsPath = Join-Path $here 'deploy.secrets.json'
$config = Get-Content $configPath -Raw | ConvertFrom-Json
$sourceRoot = Split-Path $here -Parent
if ($Environment -eq 'development') { $sourceRoot = Join-Path $sourceRoot 'ess-ta-development-source' }
$installRoot = [IO.Path]::GetFullPath($config.InstallRoot)
if ([IO.Path]::GetFullPath($PSCommandPath) -eq (Join-Path $installRoot 'deploy.ps1')) { throw 'Run deployment from the source deployment directory' }
$environmentName = ([string]$config.Environment).Trim().ToLowerInvariant()
if ($environmentName -ne $Environment) { throw "Configuration environment does not match requested environment: $Environment" }
$servicePrefix = if ($environmentName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
$frontendService = "$servicePrefix-frontend"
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
    $script:createdServices += $name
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

$ports = @([int]$config.FrontendPort, [int]$config.BackendPort, [int]$config.CaddyPort, [int]$config.CaddyAdminPort)
if (@($ports | Where-Object { $_ -lt 1 -or $_ -gt 65535 }).Count -gt 0 -or @($ports | Select-Object -Unique).Count -ne 4) { throw 'FrontendPort, BackendPort, CaddyPort and CaddyAdminPort must be valid and distinct' }
if ($Status) {
    Get-Service -Name @($frontendService,$backendService,$workerService,$caddyService) -ErrorAction SilentlyContinue
    foreach ($url in @("http://127.0.0.1:$($config.FrontendPort)/", "http://127.0.0.1:$($config.BackendPort)/health", "http://127.0.0.1:$($config.CaddyPort)/api/health", "http://127.0.0.1:$($config.CaddyPort)/", "http://127.0.0.1:$($config.CaddyAdminPort)/config/")) {
        try { Write-Host "$url : $((Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5).StatusCode)" } catch { Write-Warning "$url : unavailable" }
    }
    return
}
if ($config.ApiPrefix -ne '/api') { throw 'Attendance backend requires ApiPrefix /api' }
if ($config.FrontendPublicUrl -and ($config.FrontendPublicUrl -notmatch '^https?://[^/]+$' -or $config.FrontendPublicUrl -match 'localhost|127\.0\.0\.1')) {
    throw 'FrontendPublicUrl must be a browser reachable server origin without a trailing slash'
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
    $nodeExe = (Get-Command node.exe -ErrorAction Stop).Source
    $existingServices = @(Get-Service -Name @($frontendService,$backendService,$workerService,$caddyService) -ErrorAction SilentlyContinue)
    $legacyRunners = @('run-frontend.ps1','run-backend.ps1','run-worker.ps1','run-caddy.ps1')
    if ($existingServices.Count -gt 0 -and ((-not (Test-Path (Join-Path $installRoot 'runtime.config.json'))) -or @($legacyRunners | Where-Object { Test-Path (Join-Path $installRoot $_) }).Count -gt 0)) {
        throw 'Legacy service registrations detected. Back up data and unregister the old ESS TA services using Servy before switching to the unified installer. Do not delete application or image directories.'
    }

}

Write-Host "Source: $sourceRoot"
Write-Host "Install: $installRoot"
Write-Host "Image storage: $mediaStorage (via $uploadsAlias)"
Write-Host "Public origin: $(if ($config.FrontendPublicUrl) { $config.FrontendPublicUrl } else { 'chosen on the Windows server during deployment' })"
Write-Host "Frontend: 127.0.0.1:$($config.FrontendPort)"
Write-Host "API: 127.0.0.1:$($config.BackendPort); Caddy: :$($config.CaddyPort); Admin: 127.0.0.1:$($config.CaddyAdminPort)"
Write-Host 'Database: external MySQL service (connection read from deploy.secrets.json)'
if ($DryRun) {
    Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
    Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
    Write-Host 'Dry run completed; no files, services, or database were changed.'
    exit 0
}

if (-not $config.FrontendPublicUrl) {
    $serverHostName = [System.Net.Dns]::GetHostName()
    $suggestedOrigin = "http://${serverHostName}:$($config.CaddyPort)"
    $enteredOrigin = Read-Host "Public URL that users open [$suggestedOrigin]"
    $config.FrontendPublicUrl = if ($enteredOrigin.Trim()) { $enteredOrigin.Trim().TrimEnd('/') } else { $suggestedOrigin }
}
if ($config.FrontendPublicUrl -notmatch '^https?://[^/]+$' -or $config.FrontendPublicUrl -match 'localhost|127\.0\.0\.1') {
    throw 'FrontendPublicUrl must be a browser reachable server origin without a trailing slash'
}

$secretsDocument = Get-Content $secretsPath -Raw | ConvertFrom-Json
if ($secretsDocument.PSObject.Properties['production'] -or $secretsDocument.PSObject.Properties['development']) {
    $section = $secretsDocument.PSObject.Properties[$Environment]
    if (-not $section -or -not $section.Value) { throw "Missing $Environment section in deploy.secrets.json" }
    $secrets = $section.Value
    if ($Environment -eq 'development' -and $secretsDocument.production -and $secretsDocument.production.db -and $secrets.db) {
        $prodDb = $secretsDocument.production.db
        if ([string]$prodDb.host -eq [string]$secrets.db.host -and [int]$prodDb.port -eq [int]$secrets.db.port -and [string]$prodDb.name -eq [string]$secrets.db.name) {
            throw 'Development and production cannot use the same configured database'
        }
        if ($secretsDocument.production.JwtSecretKey -eq $secrets.JwtSecretKey -or $secretsDocument.production.ReportExportQueueKey -eq $secrets.ReportExportQueueKey) {
            throw 'Development and production must use different signing and report queue keys'
        }
    }
} elseif ($Environment -eq 'production') {
    # Backward compatible with the original flat production credentials file.
    $secrets = $secretsDocument
} else {
    throw 'Development requires a development section in deploy.secrets.json; do not reuse flat production credentials'
}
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
    (Dotenv-Line 'FRONTEND_ORIGIN' ([string]$config.FrontendPublicUrl)),
    (Dotenv-Line 'FRONTEND_URL' ([string]$config.FrontendPublicUrl)),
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

Write-Utf8 (Join-Path $frontendStage 'serve-frontend.cjs') @'
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const root = fs.realpathSync(path.join(__dirname, 'dist'));
const port = Number(process.argv[2]);
const mime = {'.html':'text/html; charset=utf-8','.js':'text/javascript; charset=utf-8','.mjs':'text/javascript; charset=utf-8','.css':'text/css; charset=utf-8','.json':'application/json','.svg':'image/svg+xml','.png':'image/png','.jpg':'image/jpeg','.jpeg':'image/jpeg','.webp':'image/webp','.ico':'image/x-icon','.woff':'font/woff','.woff2':'font/woff2','.ttf':'font/ttf','.wasm':'application/wasm'};
http.createServer((req,res) => {
  if (!['GET','HEAD'].includes(req.method)) {res.writeHead(405); return res.end();}
  let pathname;
  try {pathname = decodeURIComponent(new URL(req.url,'http://localhost').pathname);} catch {res.writeHead(400); return res.end();}
  if (pathname.includes('\\') || pathname.includes('\0') || pathname.split('/').some(s=>s.startsWith('.') && s !== '')) {res.writeHead(403); return res.end();}
  let file = path.resolve(root, '.' + pathname);
  const inside = p => p === root || p.startsWith(root + path.sep);
  if (!inside(file)) {res.writeHead(403); return res.end();}
  try {if (!fs.statSync(file).isFile()) throw Error();} catch {
    if (path.extname(pathname) || pathname.startsWith('/assets/')) {res.writeHead(404); return res.end();}
    file = path.join(root,'index.html');
  }
  try {file = fs.realpathSync(file); if (!inside(file)) {res.writeHead(403); return res.end();} const st=fs.statSync(file); res.writeHead(200,{'Content-Type':mime[path.extname(file).toLowerCase()]||'application/octet-stream','Content-Length':st.size,'Cache-Control':'no-cache','X-Content-Type-Options':'nosniff'}); if(req.method==='HEAD') return res.end(); const stream=fs.createReadStream(file); stream.on('error',()=>res.destroy()); stream.pipe(res);} catch {res.writeHead(404);res.end();}
}).listen(port,'127.0.0.1',()=>console.log('ESS frontend listening on '+port));
'@
Assert-Path (Join-Path $frontendStage 'dist\index.html') 'Frontend build'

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
        reverse_proxy 127.0.0.1:$($config.FrontendPort)
    }
}
"@
$candidateCaddy = Join-Path $staging 'Caddyfile'
Write-Utf8 $candidateCaddy $newCaddy
& $caddyExe validate --config $candidateCaddy --adapter caddyfile
Assert-Exit 'Validate Caddy configuration'

$services = @([string]$caddyService, [string]$frontendService, [string]$workerService, [string]$backendService)
$runnerNames = @('deploy.ps1','runtime.config.json')
$runningBefore = @($services | Where-Object { (Get-Service -Name $_ -ErrorAction SilentlyContinue).Status -eq 'Running' })
$createdServices = @()
$swapStarted = $false
try {
    if (Test-Path $caddyfile) { $oldCaddyfile = Get-Content $caddyfile -Raw }
    foreach ($runner in $runnerNames) {
        $runnerPath = Join-Path $installRoot $runner
        if (Test-Path $runnerPath) { Copy-Item $runnerPath (Join-Path $backup $runner) }
    }
    $swapStarted = $true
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
    Remove-Item (Join-Path $backend '.venv') -Recurse -Force
    Push-Location $backend
    try {
        & $pythonExe -m venv .venv; Assert-Exit 'Create final Python environment'
        & (Join-Path $backend '.venv\Scripts\python.exe') -m pip install -r requirements.txt; Assert-Exit 'Install final backend dependencies'
    } finally { Pop-Location }
    Write-Utf8 $caddyfile $newCaddy
    # Install a stable copy of this one script; no source checkout is required at service startup.
    $installedScript = Join-Path $installRoot 'deploy.ps1'
    if ([IO.Path]::GetFullPath($PSCommandPath) -eq [IO.Path]::GetFullPath($installedScript)) { throw 'Run deployment from the source deployment directory, not the installed service script' }
    Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force
    $runtimeConfig = @{ FrontendPort = [int]$config.FrontendPort; BackendPort = [int]$config.BackendPort; NodeExe = $nodeExe }
    Write-Utf8 (Join-Path $installRoot 'runtime.config.json') ($runtimeConfig | ConvertTo-Json)
    Ensure-Service $frontendService $installedScript '-Mode Frontend'
    Ensure-Service $backendService $installedScript '-Mode Backend'
    Ensure-Service $workerService $installedScript '-Mode Worker'
    Ensure-Service $caddyService $installedScript '-Mode Caddy'
    Start-Service -Name $backendService
    Wait-Health "http://127.0.0.1:$($config.BackendPort)/health"
    Start-Service -Name $workerService
    if ((Get-Service -Name $workerService).Status -ne 'Running') { throw 'Report worker did not start' }
    Start-Service -Name $frontendService
    Wait-Health "http://127.0.0.1:$($config.FrontendPort)/"
    Start-Service -Name $caddyService
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)$($config.ApiPrefix)/health"
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)/"
    Wait-Health "http://127.0.0.1:$($config.CaddyAdminPort)/config/"
    Write-Host "Deployment healthy at $($config.FrontendPublicUrl)" -ForegroundColor Green
    Write-Host "Backup: $backup"
} catch {
    $failure = $_
    if (-not $swapStarted) { throw $failure }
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
    foreach ($runner in $runnerNames) {
        $saved = Join-Path $backup $runner
        $target = Join-Path $installRoot $runner
        if (Test-Path $saved) { Copy-Item $saved $target -Force }
        elseif (Test-Path $target) { Remove-Item $target -Force }
    }
    foreach ($name in $createdServices) { & sc.exe delete $name | Out-Null }
    foreach ($name in @($backendService,$workerService,$frontendService,$caddyService)) {
        if ($runningBefore -contains $name) { Start-Service -Name $name -ErrorAction SilentlyContinue }
    }
    throw $failure
} finally {
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue }
}
