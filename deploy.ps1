#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun, [switch]$Status, [switch]$TestSQLite, [switch]$Apply, [switch]$Rollback, [ValidateSet('production','development')][string]$Environment = 'production', [ValidatePattern('^[A-Za-z],
    [ValidateSet('Deploy','Frontend','Backend','Caddy')][string]$Mode = 'Deploy')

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
        $logs = Join-Path $InstallRoot 'logs\backend'
        New-Item -ItemType Directory -Path $logs -Force | Out-Null
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $process = Start-Process -FilePath $python -ArgumentList @('-m','uvicorn','app.main:app','--host','127.0.0.1','--port',"$Port",'--no-use-colors') -WorkingDirectory (Get-Location).Path -RedirectStandardOutput (Join-Path $logs "stdout-$stamp.log") -RedirectStandardError (Join-Path $logs "stderr-$stamp.log") -NoNewWindow -PassThru -Wait
        exit $process.ExitCode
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

$here = $PSScriptRoot
$profile = if ($Environment -and $Environment -ne 'production') { ".$Environment" } else { '' }
$configPath = Join-Path $here "deploy$profile.config.json"
$secretsPath = Join-Path $here "deploy$profile.secrets.json"
$profileArgs = @()
$profileArgs = @('-Environment', $Environment)
$config = Get-Content $configPath -Raw | ConvertFrom-Json
$sourceRoot = Split-Path $here -Parent
if ($Drive) {
    $folder = if ($Environment -eq 'development') { 'ess_ta_dev' } else { 'ess_ta' }
    $prefix = if ($Environment -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    $newRoot = ('{0}:\ESS\{1}' -f $Drive, $folder)
    if ($config.InstallRoot -ne $newRoot -and ((Test-Path (Join-Path $config.InstallRoot 'runtime.config.json')) -or @(Get-Service -Name @("$prefix-frontend","$prefix-backend","$prefix-caddy") -ErrorAction SilentlyContinue).Count)) { throw 'Already installed; drive relocation is not an update' }
    if (!(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | Where-Object { $_.DeviceID -eq ($Drive + ':') })) { throw "Local fixed drive $Drive is not available" }
    $config.InstallRoot = $newRoot
    $config.MediaStoragePath = Join-Path $newRoot 'at_image'
}
$installRoot = [IO.Path]::GetFullPath($config.InstallRoot)
if ([IO.Path]::GetFullPath($PSCommandPath) -eq (Join-Path $installRoot 'deploy.ps1')) { throw 'Run deployment from the source deployment directory' }
$environmentName = ([string]$config.Environment).Trim().ToLowerInvariant()
if ($environmentName -notin @('production', 'development')) { throw 'Environment must be production or development' }
if ($Environment -and $Environment -ne $environmentName) { throw 'Selected environment does not match configuration' }
if ($TestSQLite -and $environmentName -eq 'production') { throw 'TestSQLite is restricted to non-production' }
$dbDriver = if ($TestSQLite) { 'sqlite' } else { 'mysql' }
$servicePrefix = if ($environmentName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
if ($config.ServicePrefix -and [string]$config.ServicePrefix -ne $servicePrefix) { throw 'ServicePrefix must match the selected environment' }
if ($environmentName -eq 'development') {

    $sourceRoot = Join-Path $here "sources-$environmentName"
    $production = Get-Content (Join-Path $here 'deploy.config.json') -Raw | ConvertFrom-Json
    $prodRoot = [IO.Path]::GetFullPath([string]$production.InstallRoot).TrimEnd('\')
    $candidateRoot = $installRoot.TrimEnd('\')
    if ($candidateRoot -eq $prodRoot -or $candidateRoot.StartsWith($prodRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or $prodRoot.StartsWith($candidateRoot+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Non-production installation must be separate from production' }
    $prodMedia = [IO.Path]::GetFullPath([string]$production.MediaStoragePath).TrimEnd('\')
    $candidateMedia = [IO.Path]::GetFullPath([string]$config.MediaStoragePath).TrimEnd('\')
    if ($candidateMedia -eq $prodMedia -or $candidateMedia.StartsWith($prodMedia+'\',[StringComparison]::OrdinalIgnoreCase) -or $prodMedia.StartsWith($candidateMedia+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Non-production media must be separate from production' }
    $prodPorts = @($production.FrontendPort,$production.BackendPort,$production.CaddyPort,$production.CaddyAdminPort)
    if (@(@($config.FrontendPort,$config.BackendPort,$config.CaddyPort,$config.CaddyAdminPort) | Where-Object { $_ -in $prodPorts }).Count) { throw 'Non-production ports must not overlap production' }
}

if ($environmentName -eq 'production' -and (Test-Path (Join-Path $here 'deploy.development.config.json'))) {
    $other = Get-Content (Join-Path $here 'deploy.development.config.json') -Raw | ConvertFrom-Json
    foreach ($pair in @(@($installRoot,[string]$other.InstallRoot),@([string]$config.MediaStoragePath,[string]$other.MediaStoragePath),@($installRoot,[string]$other.MediaStoragePath),@([string]$config.MediaStoragePath,[string]$other.InstallRoot))) {
        $left = [IO.Path]::GetFullPath($pair[0]).TrimEnd('\')
        $right = [IO.Path]::GetFullPath($pair[1]).TrimEnd('\')
        if ($left -eq $right -or $left.StartsWith($right+'\',[StringComparison]::OrdinalIgnoreCase) -or $right.StartsWith($left+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Production and development storage must be separate' }
    }
    $otherPorts = @($other.FrontendPort,$other.BackendPort,$other.CaddyPort,$other.CaddyAdminPort)
    if (@(@($config.FrontendPort,$config.BackendPort,$config.CaddyPort,$config.CaddyAdminPort) | Where-Object { $_ -in $otherPorts }).Count) { throw 'Production ports must not overlap development' }
}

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
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$staging = Join-Path $installRoot "staging-$stamp"
$backup = Join-Path $installRoot "backup-$stamp"
$backendStage = Join-Path $staging 'backend'
$frontendStage = Join-Path $staging 'frontend'
$caddyfile = Join-Path $installRoot 'Caddyfile'
$statePath = Join-Path $installRoot 'deployment-state.json'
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
function Assert-PortsAvailable {
    foreach ($port in $ports) {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
        if ($listeners.Count -gt 0) {
            $owners = ($listeners | Select-Object -ExpandProperty OwningProcess -Unique) -join ', '
            throw "Configured port $port is already listening (PID: $owners). Resolve the conflict before deploying; no unrelated process will be stopped."
        }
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

function Read-DeploymentState {
    if (Test-Path $statePath) { return (Get-Content $statePath -Raw | ConvertFrom-Json) }
}
function Save-DeploymentState($value) {
    $temp = "$statePath.tmp"
    Write-Utf8 $temp ($value | ConvertTo-Json -Depth 12)
    if (Test-Path $statePath) { [IO.File]::Replace($temp, $statePath, "$statePath.bak") }
    else { [IO.File]::Move($temp, $statePath) }
}
function Test-DeploymentHealth {
    foreach ($name in @($backendService,$frontendService,$caddyService)) {
        if ((Get-Service -Name $name -ErrorAction SilentlyContinue).Status -ne 'Running') { throw "Service not running: $name" }
    }
    foreach ($url in @("http://127.0.0.1:$($config.BackendPort)/health","http://127.0.0.1:$($config.FrontendPort)/","http://127.0.0.1:$($config.CaddyPort)/api/health","http://127.0.0.1:$($config.CaddyPort)/","http://127.0.0.1:$($config.CaddyAdminPort)/config/")) { Wait-Health $url }
}
function Stop-AttendanceServices {
    foreach ($name in @($caddyService,$frontendService,$backendService)) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction Stop }
    }
}
function Start-AttendanceServices {
    foreach ($name in @($backendService,$frontendService,$caddyService)) {
        if ((Get-Service -Name $name -ErrorAction Stop).Status -ne 'Running') { Start-Service -Name $name }
    }
}
function Invoke-PreviousRelease {
    $state = Read-DeploymentState
    if (!$state -or !$state.Previous -or !$state.PreviousBackup) { throw 'No previous successful managed release is available' }
    $previous = [IO.Path]::GetFullPath([string]$state.PreviousBackup)
    if ((Split-Path $previous -Parent) -ne $installRoot -or (Split-Path $previous -Leaf) -notlike 'backup-*') { throw 'Invalid rollback snapshot path' }
    $names = @('backend','frontend','deploy.ps1','runtime.config.json','Caddyfile')
    foreach ($name in $names) { Assert-Path (Join-Path $previous $name) "Previous release $name"; Assert-Path (Join-Path $installRoot $name) "Current release $name" }
    if ($state.Current.ConfigHash -ne $state.Previous.ConfigHash -or $state.Current.SecretsHash -ne $state.Previous.SecretsHash -or $state.Current.Origin -ne $state.Previous.Origin) { throw 'Configuration or secrets changed between releases; manual rollback review required' }
    if ((Get-FileHash $configPath).Hash -ne $state.Current.ConfigHash -or (Get-FileHash $secretsPath).Hash -ne $state.Current.SecretsHash) { throw 'Configuration or secrets changed since deployment; manual rollback review required' }
    $holding = Join-Path $installRoot ("backup-rollback-" + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
    New-Item -ItemType Directory -Path $holding | Out-Null
    $moved = @()
    $restored = @()
    try {
        Stop-AttendanceServices
        Assert-PortsAvailable
        foreach ($name in $names) {
            Move-Item -LiteralPath (Join-Path $installRoot $name) -Destination (Join-Path $holding $name)
            $moved += $name
            Move-Item -LiteralPath (Join-Path $previous $name) -Destination (Join-Path $installRoot $name)
            $restored += $name
        }
        Start-AttendanceServices
        Test-DeploymentHealth
        Save-DeploymentState @{ Current=$state.Previous; Previous=$state.Current; PreviousBackup=$holding; LastVersion=$state.LastVersion }
        Write-Host "Rollback successful: V$($state.Previous.Version)" -ForegroundColor Green
    } catch {
        $failure = $_
        Stop-AttendanceServices
        foreach ($name in $restored) { Move-Item -LiteralPath (Join-Path $installRoot $name) -Destination (Join-Path $previous $name) }
        foreach ($name in $moved) { Move-Item -LiteralPath (Join-Path $holding $name) -Destination (Join-Path $installRoot $name) }
        Start-AttendanceServices
        Test-DeploymentHealth
        throw $failure
    }
}
function Show-DeploymentMenu {
    while ($true) {
        $state = Read-DeploymentState
        Write-Host ''
        Write-Host "ESS Attendance Deployment Manager" -ForegroundColor Cyan
        Write-Host "Environment: $environmentName | Root: $installRoot"
        if ($state) { Write-Host "Current: V$($state.Current.Version) | Previous: $(if ($state.Previous) { 'V' + $state.Previous.Version } else { 'None' })" }
        else { Write-Host 'Current: not yet version-tracked' }
        Write-Host "Frontend $($config.FrontendPort) | Backend $($config.BackendPort) | Caddy $($config.CaddyPort) | Admin $($config.CaddyAdminPort)"
        Write-Host '1) Initial installation'
        Write-Host '2) Update complete deployment'
        Write-Host '4) Service status / health check'
        Write-Host '5) Start all services'
        Write-Host '6) Stop all services'
        Write-Host '7) Restart all services'
        Write-Host '9) Rollback complete deployment'
        Write-Host '0) Exit'
        try {
            switch (Read-Host 'Select an option') {
                '1' {
                    if (Test-Path (Join-Path $installRoot 'runtime.config.json')) { Write-Warning 'Already installed; use Update (2)'; break }
                    $installArgs = @()
                    $available = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | Select-Object -ExpandProperty DeviceID)
                    Write-Host "Available local drives: $($available -join ', ')"
                    Write-Host 'Recommended: a separate data drive such as D or E, if available.'
                    $choice = (Read-Host 'Installation drive letter').Trim().TrimEnd(':').ToUpperInvariant()
                    if (($choice + ':') -notin $available) { throw 'Choose an available local drive' }
                    $installArgs = @('-Drive', $choice)
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @profileArgs @installArgs -Apply
                    Assert-Exit 'Installation'
                    return
                }
                '2' {
                    if (!(Test-Path (Join-Path $installRoot 'runtime.config.json'))) { Write-Warning 'Not installed; use Initial installation (1)'; break }
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @profileArgs -Apply
                    Assert-Exit 'Update'
                }
                '4' { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @profileArgs -Status }
                '5' { Start-AttendanceServices; Test-DeploymentHealth }
                '6' { Stop-AttendanceServices }
                '7' { Stop-AttendanceServices; Start-AttendanceServices; Test-DeploymentHealth }
                '9' { if ((Read-Host 'Restore previous application release? Type YES') -ceq 'YES') { Invoke-PreviousRelease } }
                '0' { return }
                default { Write-Warning 'Invalid choice' }
            }
        } catch { Write-Warning $_.Exception.Message }
    }
}

if ($Rollback) { Invoke-PreviousRelease; return }
if (!$DryRun -and !$Status -and !$TestSQLite -and !$Apply) { Show-DeploymentMenu; return }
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
    Assert-Path ([IO.Path]::GetPathRoot($installRoot)) 'Installation drive'
    if ($Drive) { $config | ConvertTo-Json -Depth 10 | Set-Content $configPath -Encoding UTF8 }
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
    if ($existingServices.Count -eq 0) { Assert-PortsAvailable }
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
Write-Host "Database driver: $dbDriver"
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

$secrets = Get-Content $secretsPath -Raw | ConvertFrom-Json
if ($Environment -and $environmentName -ne 'production' -and !$TestSQLite -and (Test-Path (Join-Path $here 'deploy.secrets.json'))) {
    $productionSecrets = Get-Content (Join-Path $here 'deploy.secrets.json') -Raw | ConvertFrom-Json
    if ($secrets.db.name -eq $productionSecrets.db.name) { throw 'Non-production must use a different database name' }
    if ($secrets.JwtSecretKey -eq $productionSecrets.JwtSecretKey) { throw 'Non-production must use a different JWT secret' }
}
if ([string]$secrets.JwtSecretKey -match '^REPLACE_' -or ([string]$secrets.JwtSecretKey).Length -lt 32) { throw 'Set a unique JwtSecretKey of at least 32 characters' }
if ([string]$secrets.ReportExportQueueKey -match '^REPLACE_' -or ([string]$secrets.ReportExportQueueKey).Length -lt 16) { throw 'Set a unique ReportExportQueueKey of at least 16 characters' }
if (-not $TestSQLite -and (-not $secrets.db -or [string]$secrets.db.host -match '^REPLACE_|^$' -or [string]$secrets.db.name -match '^REPLACE_|^$' -or [string]$secrets.db.user -match '^REPLACE_|^$' -or [string]$secrets.db.password -match '^REPLACE_|^$' -or [int]$secrets.db.port -lt 1)) {
    throw 'Set db.host, db.port, db.name, db.user, and db.password in deploy.secrets.json'
}
Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
Assert-Path (Join-Path $backendSource 'requirements.txt') 'Python requirements'
Assert-Path (Join-Path $frontendSource 'package-lock.json') 'npm lockfile'
$priorState = Read-DeploymentState
$backendCommit = (& git -C $backendSource rev-parse HEAD).Trim(); Assert-Exit 'Read backend commit'
$frontendCommit = (& git -C $frontendSource rev-parse HEAD).Trim(); Assert-Exit 'Read frontend commit'
$release = @{ BackendCommit=$backendCommit; FrontendCommit=$frontendCommit; InstallerHash=(Get-FileHash $PSCommandPath).Hash; ConfigHash=(Get-FileHash $configPath).Hash; SecretsHash=(Get-FileHash $secretsPath).Hash; Origin=[string]$config.FrontendPublicUrl; DatabaseDriver=$dbDriver }
if ($priorState -and @($release.Keys | Where-Object { [string]$release[$_] -ne [string]$priorState.Current.$_ }).Count -eq 0) {
    try { Test-DeploymentHealth; Write-Host "V$($priorState.Current.Version) is up to date; no rebuild required." -ForegroundColor Green; exit 0 }
    catch { Write-Warning 'Current deployment is unhealthy; rebuilding.' }
}
$release.Version = if ($priorState) { [int]$priorState.LastVersion + 1 } else { 1 }
$release.DeployedAt = (Get-Date).ToString('o')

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
    "DB_DRIVER=$dbDriver",
    "DB_ENGINE=$dbDriver",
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
if ($TestSQLite) {
    $dbDir = Join-Path $installRoot 'database'
    New-Item -ItemType Directory -Path $dbDir -Force | Out-Null
    $envLines += (Dotenv-Line 'SQLITE_DB_FILE' (Join-Path $dbDir 'ci-test.db'))
    $envLines += (Dotenv-Line 'SQLITE_PATH' (Join-Path $dbDir 'ci-test.db'))
} else {
    $envLines += @(
        (Dotenv-Line 'DB_HOST' ([string]$secrets.db.host)),
        "DB_PORT=$([int]$secrets.db.port)",
        (Dotenv-Line 'DB_NAME' ([string]$secrets.db.name)),
        (Dotenv-Line 'DB_USER' ([string]$secrets.db.user)),
        (Dotenv-Line 'DB_PASSWORD' ([string]$secrets.db.password))
    )
}
Write-Utf8 (Join-Path $backendStage '.env') ($envLines -join "`n")
Write-Utf8 (Join-Path $frontendStage '.env.production') "VITE_API_BASE_URL=same-origin`n"

Push-Location $backendStage
try {
    & $pythonExe -m venv .venv; Assert-Exit 'Create Python environment'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -m pip install -r requirements.txt; Assert-Exit 'Install backend dependencies'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from app.core.config import settings; assert settings.DB_DRIVER == '$dbDriver'; print('Database configuration accepted')"
    Assert-Exit 'Validate backend database configuration'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from sqlalchemy import text; from app.core.database import engine; connection=engine.connect(); print(connection.execute(text('SELECT 1')).scalar()); connection.close()"
    Assert-Exit 'Connect to selected database'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from app.main import app; print('Backend application import passed')"
    Assert-Exit 'Import backend application'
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
    Assert-PortsAvailable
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
    Ensure-Service $caddyService $installedScript '-Mode Caddy'
    Start-Service -Name $backendService
    Wait-Health "http://127.0.0.1:$($config.BackendPort)/health"
    Start-Service -Name $frontendService
    Wait-Health "http://127.0.0.1:$($config.FrontendPort)/"
    Start-Service -Name $caddyService
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)$($config.ApiPrefix)/health"
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)/"
    Wait-Health "http://127.0.0.1:$($config.CaddyAdminPort)/config/"
    if ($null -ne $oldCaddyfile) { Write-Utf8 (Join-Path $backup 'Caddyfile') $oldCaddyfile }
    Save-DeploymentState @{ Current=$release; Previous=$(if ($priorState) { $priorState.Current } else { $null }); PreviousBackup=$(if ($priorState) { $backup } else { $null }); LastVersion=$release.Version }
    Write-Host "Global deployment version: V$($release.Version)" -ForegroundColor Green
    # Retire only after successful health checks. Keep rollback service registration until then.
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) {
        & sc.exe delete $workerService | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "Retired patrol worker is stopped but could not be unregistered: $workerService" }
    }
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
)][string]$Drive,
    [ValidateSet('Deploy','Frontend','Backend','Caddy')][string]$Mode = 'Deploy')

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
        $logs = Join-Path $InstallRoot 'logs\backend'
        New-Item -ItemType Directory -Path $logs -Force | Out-Null
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        $process = Start-Process -FilePath $python -ArgumentList @('-m','uvicorn','app.main:app','--host','127.0.0.1','--port',"$Port",'--no-use-colors') -WorkingDirectory (Get-Location).Path -RedirectStandardOutput (Join-Path $logs "stdout-$stamp.log") -RedirectStandardError (Join-Path $logs "stderr-$stamp.log") -NoNewWindow -PassThru -Wait
        exit $process.ExitCode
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

$here = $PSScriptRoot
$profile = if ($Environment -and $Environment -ne 'production') { ".$Environment" } else { '' }
$configPath = Join-Path $here "deploy$profile.config.json"
$secretsPath = Join-Path $here "deploy$profile.secrets.json"
$profileArgs = @()
$profileArgs = @('-Environment', $Environment)
$config = Get-Content $configPath -Raw | ConvertFrom-Json
$sourceRoot = Split-Path $here -Parent
if ($Drive) {
    $folder = if ($Environment -eq 'development') { 'ess_ta_dev' } else { 'ess_ta' }
    $prefix = if ($Environment -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    $newRoot = ('{0}:\ESS\{1}' -f $Drive, $folder)
    if ($config.InstallRoot -ne $newRoot -and ((Test-Path (Join-Path $config.InstallRoot 'runtime.config.json')) -or @(Get-Service -Name @("$prefix-frontend","$prefix-backend","$prefix-caddy") -ErrorAction SilentlyContinue).Count)) { throw 'Already installed; drive relocation is not an update' }
    if (!(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | Where-Object { $_.DeviceID -eq ($Drive + ':') })) { throw "Local fixed drive $Drive is not available" }
    $config.InstallRoot = $newRoot
    $config.MediaStoragePath = Join-Path $newRoot 'at_image'
}
$installRoot = [IO.Path]::GetFullPath($config.InstallRoot)
if ([IO.Path]::GetFullPath($PSCommandPath) -eq (Join-Path $installRoot 'deploy.ps1')) { throw 'Run deployment from the source deployment directory' }
$environmentName = ([string]$config.Environment).Trim().ToLowerInvariant()
if ($environmentName -notin @('production', 'development')) { throw 'Environment must be production or development' }
if ($Environment -and $Environment -ne $environmentName) { throw 'Selected environment does not match configuration' }
if ($TestSQLite -and $environmentName -eq 'production') { throw 'TestSQLite is restricted to non-production' }
$dbDriver = if ($TestSQLite) { 'sqlite' } else { 'mysql' }
$servicePrefix = if ($environmentName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
if ($config.ServicePrefix -and [string]$config.ServicePrefix -ne $servicePrefix) { throw 'ServicePrefix must match the selected environment' }
if ($environmentName -eq 'development') {
    if ([IO.Path]::GetPathRoot($installRoot) -ne 'D:\' -or [IO.Path]::GetPathRoot([IO.Path]::GetFullPath([string]$config.MediaStoragePath)) -ne 'D:\') { throw 'Development installation and media storage must be on drive D' }

    $sourceRoot = Join-Path $here "sources-$environmentName"
    $production = Get-Content (Join-Path $here 'deploy.config.json') -Raw | ConvertFrom-Json
    $prodRoot = [IO.Path]::GetFullPath([string]$production.InstallRoot).TrimEnd('\')
    $candidateRoot = $installRoot.TrimEnd('\')
    if ($candidateRoot -eq $prodRoot -or $candidateRoot.StartsWith($prodRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or $prodRoot.StartsWith($candidateRoot+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Non-production installation must be separate from production' }
    $prodMedia = [IO.Path]::GetFullPath([string]$production.MediaStoragePath).TrimEnd('\')
    $candidateMedia = [IO.Path]::GetFullPath([string]$config.MediaStoragePath).TrimEnd('\')
    if ($candidateMedia -eq $prodMedia -or $candidateMedia.StartsWith($prodMedia+'\',[StringComparison]::OrdinalIgnoreCase) -or $prodMedia.StartsWith($candidateMedia+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Non-production media must be separate from production' }
    $prodPorts = @($production.FrontendPort,$production.BackendPort,$production.CaddyPort,$production.CaddyAdminPort)
    if (@(@($config.FrontendPort,$config.BackendPort,$config.CaddyPort,$config.CaddyAdminPort) | Where-Object { $_ -in $prodPorts }).Count) { throw 'Non-production ports must not overlap production' }
}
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
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$staging = Join-Path $installRoot "staging-$stamp"
$backup = Join-Path $installRoot "backup-$stamp"
$backendStage = Join-Path $staging 'backend'
$frontendStage = Join-Path $staging 'frontend'
$caddyfile = Join-Path $installRoot 'Caddyfile'
$statePath = Join-Path $installRoot 'deployment-state.json'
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
function Assert-PortsAvailable {
    foreach ($port in $ports) {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
        if ($listeners.Count -gt 0) {
            $owners = ($listeners | Select-Object -ExpandProperty OwningProcess -Unique) -join ', '
            throw "Configured port $port is already listening (PID: $owners). Resolve the conflict before deploying; no unrelated process will be stopped."
        }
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

function Read-DeploymentState {
    if (Test-Path $statePath) { return (Get-Content $statePath -Raw | ConvertFrom-Json) }
}
function Save-DeploymentState($value) {
    $temp = "$statePath.tmp"
    Write-Utf8 $temp ($value | ConvertTo-Json -Depth 12)
    if (Test-Path $statePath) { [IO.File]::Replace($temp, $statePath, "$statePath.bak") }
    else { [IO.File]::Move($temp, $statePath) }
}
function Test-DeploymentHealth {
    foreach ($name in @($backendService,$frontendService,$caddyService)) {
        if ((Get-Service -Name $name -ErrorAction SilentlyContinue).Status -ne 'Running') { throw "Service not running: $name" }
    }
    foreach ($url in @("http://127.0.0.1:$($config.BackendPort)/health","http://127.0.0.1:$($config.FrontendPort)/","http://127.0.0.1:$($config.CaddyPort)/api/health","http://127.0.0.1:$($config.CaddyPort)/","http://127.0.0.1:$($config.CaddyAdminPort)/config/")) { Wait-Health $url }
}
function Stop-AttendanceServices {
    foreach ($name in @($caddyService,$frontendService,$backendService)) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction Stop }
    }
}
function Start-AttendanceServices {
    foreach ($name in @($backendService,$frontendService,$caddyService)) {
        if ((Get-Service -Name $name -ErrorAction Stop).Status -ne 'Running') { Start-Service -Name $name }
    }
}
function Invoke-PreviousRelease {
    $state = Read-DeploymentState
    if (!$state -or !$state.Previous -or !$state.PreviousBackup) { throw 'No previous successful managed release is available' }
    $previous = [IO.Path]::GetFullPath([string]$state.PreviousBackup)
    if ((Split-Path $previous -Parent) -ne $installRoot -or (Split-Path $previous -Leaf) -notlike 'backup-*') { throw 'Invalid rollback snapshot path' }
    $names = @('backend','frontend','deploy.ps1','runtime.config.json','Caddyfile')
    foreach ($name in $names) { Assert-Path (Join-Path $previous $name) "Previous release $name"; Assert-Path (Join-Path $installRoot $name) "Current release $name" }
    if ($state.Current.ConfigHash -ne $state.Previous.ConfigHash -or $state.Current.SecretsHash -ne $state.Previous.SecretsHash -or $state.Current.Origin -ne $state.Previous.Origin) { throw 'Configuration or secrets changed between releases; manual rollback review required' }
    if ((Get-FileHash $configPath).Hash -ne $state.Current.ConfigHash -or (Get-FileHash $secretsPath).Hash -ne $state.Current.SecretsHash) { throw 'Configuration or secrets changed since deployment; manual rollback review required' }
    $holding = Join-Path $installRoot ("backup-rollback-" + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
    New-Item -ItemType Directory -Path $holding | Out-Null
    $moved = @()
    $restored = @()
    try {
        Stop-AttendanceServices
        Assert-PortsAvailable
        foreach ($name in $names) {
            Move-Item -LiteralPath (Join-Path $installRoot $name) -Destination (Join-Path $holding $name)
            $moved += $name
            Move-Item -LiteralPath (Join-Path $previous $name) -Destination (Join-Path $installRoot $name)
            $restored += $name
        }
        Start-AttendanceServices
        Test-DeploymentHealth
        Save-DeploymentState @{ Current=$state.Previous; Previous=$state.Current; PreviousBackup=$holding; LastVersion=$state.LastVersion }
        Write-Host "Rollback successful: V$($state.Previous.Version)" -ForegroundColor Green
    } catch {
        $failure = $_
        Stop-AttendanceServices
        foreach ($name in $restored) { Move-Item -LiteralPath (Join-Path $installRoot $name) -Destination (Join-Path $previous $name) }
        foreach ($name in $moved) { Move-Item -LiteralPath (Join-Path $holding $name) -Destination (Join-Path $installRoot $name) }
        Start-AttendanceServices
        Test-DeploymentHealth
        throw $failure
    }
}
function Show-DeploymentMenu {
    while ($true) {
        $state = Read-DeploymentState
        Write-Host ''
        Write-Host "ESS Attendance Deployment Manager" -ForegroundColor Cyan
        Write-Host "Environment: $environmentName | Root: $installRoot"
        if ($state) { Write-Host "Current: V$($state.Current.Version) | Previous: $(if ($state.Previous) { 'V' + $state.Previous.Version } else { 'None' })" }
        else { Write-Host 'Current: not yet version-tracked' }
        Write-Host "Frontend $($config.FrontendPort) | Backend $($config.BackendPort) | Caddy $($config.CaddyPort) | Admin $($config.CaddyAdminPort)"
        Write-Host '1) Initial installation'
        Write-Host '2) Update complete deployment'
        Write-Host '4) Service status / health check'
        Write-Host '5) Start all services'
        Write-Host '6) Stop all services'
        Write-Host '7) Restart all services'
        Write-Host '9) Rollback complete deployment'
        Write-Host '0) Exit'
        try {
            switch (Read-Host 'Select an option') {
                '1' {
                    if (Test-Path (Join-Path $installRoot 'runtime.config.json')) { Write-Warning 'Already installed; use Update (2)'; break }
                    $installArgs = @()
                    if ($environmentName -eq 'production') {
                        $choice = (Read-Host 'Installation drive (C or D)').Trim().ToUpperInvariant()
                        if ($choice -notin @('C','D')) { throw 'Select C or D' }
                        $installArgs = @('-Drive', $choice)
                    }
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @profileArgs @installArgs -Apply
                    Assert-Exit 'Installation'
                    return
                }
                '2' {
                    if (!(Test-Path (Join-Path $installRoot 'runtime.config.json'))) { Write-Warning 'Not installed; use Initial installation (1)'; break }
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @profileArgs -Apply
                    Assert-Exit 'Update'
                }
                '4' { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @profileArgs -Status }
                '5' { Start-AttendanceServices; Test-DeploymentHealth }
                '6' { Stop-AttendanceServices }
                '7' { Stop-AttendanceServices; Start-AttendanceServices; Test-DeploymentHealth }
                '9' { if ((Read-Host 'Restore previous application release? Type YES') -ceq 'YES') { Invoke-PreviousRelease } }
                '0' { return }
                default { Write-Warning 'Invalid choice' }
            }
        } catch { Write-Warning $_.Exception.Message }
    }
}

if ($Rollback) { Invoke-PreviousRelease; return }
if (!$DryRun -and !$Status -and !$TestSQLite -and !$Apply) { Show-DeploymentMenu; return }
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
    Assert-Path ([IO.Path]::GetPathRoot($installRoot)) 'Installation drive'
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
    if ($existingServices.Count -eq 0) { Assert-PortsAvailable }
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
Write-Host "Database driver: $dbDriver"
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

$secrets = Get-Content $secretsPath -Raw | ConvertFrom-Json
if ($Environment -and $environmentName -ne 'production' -and !$TestSQLite -and (Test-Path (Join-Path $here 'deploy.secrets.json'))) {
    $productionSecrets = Get-Content (Join-Path $here 'deploy.secrets.json') -Raw | ConvertFrom-Json
    if ($secrets.db.name -eq $productionSecrets.db.name) { throw 'Non-production must use a different database name' }
    if ($secrets.JwtSecretKey -eq $productionSecrets.JwtSecretKey) { throw 'Non-production must use a different JWT secret' }
}
if ([string]$secrets.JwtSecretKey -match '^REPLACE_' -or ([string]$secrets.JwtSecretKey).Length -lt 32) { throw 'Set a unique JwtSecretKey of at least 32 characters' }
if ([string]$secrets.ReportExportQueueKey -match '^REPLACE_' -or ([string]$secrets.ReportExportQueueKey).Length -lt 16) { throw 'Set a unique ReportExportQueueKey of at least 16 characters' }
if (-not $TestSQLite -and (-not $secrets.db -or [string]$secrets.db.host -match '^REPLACE_|^$' -or [string]$secrets.db.name -match '^REPLACE_|^$' -or [string]$secrets.db.user -match '^REPLACE_|^$' -or [string]$secrets.db.password -match '^REPLACE_|^$' -or [int]$secrets.db.port -lt 1)) {
    throw 'Set db.host, db.port, db.name, db.user, and db.password in deploy.secrets.json'
}
Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
Assert-Path (Join-Path $backendSource 'requirements.txt') 'Python requirements'
Assert-Path (Join-Path $frontendSource 'package-lock.json') 'npm lockfile'
$priorState = Read-DeploymentState
$backendCommit = (& git -C $backendSource rev-parse HEAD).Trim(); Assert-Exit 'Read backend commit'
$frontendCommit = (& git -C $frontendSource rev-parse HEAD).Trim(); Assert-Exit 'Read frontend commit'
$release = @{ BackendCommit=$backendCommit; FrontendCommit=$frontendCommit; InstallerHash=(Get-FileHash $PSCommandPath).Hash; ConfigHash=(Get-FileHash $configPath).Hash; SecretsHash=(Get-FileHash $secretsPath).Hash; Origin=[string]$config.FrontendPublicUrl; DatabaseDriver=$dbDriver }
if ($priorState -and @($release.Keys | Where-Object { [string]$release[$_] -ne [string]$priorState.Current.$_ }).Count -eq 0) {
    try { Test-DeploymentHealth; Write-Host "V$($priorState.Current.Version) is up to date; no rebuild required." -ForegroundColor Green; exit 0 }
    catch { Write-Warning 'Current deployment is unhealthy; rebuilding.' }
}
$release.Version = if ($priorState) { [int]$priorState.LastVersion + 1 } else { 1 }
$release.DeployedAt = (Get-Date).ToString('o')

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
    "DB_DRIVER=$dbDriver",
    "DB_ENGINE=$dbDriver",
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
if ($TestSQLite) {
    $dbDir = Join-Path $installRoot 'database'
    New-Item -ItemType Directory -Path $dbDir -Force | Out-Null
    $envLines += (Dotenv-Line 'SQLITE_DB_FILE' (Join-Path $dbDir 'ci-test.db'))
    $envLines += (Dotenv-Line 'SQLITE_PATH' (Join-Path $dbDir 'ci-test.db'))
} else {
    $envLines += @(
        (Dotenv-Line 'DB_HOST' ([string]$secrets.db.host)),
        "DB_PORT=$([int]$secrets.db.port)",
        (Dotenv-Line 'DB_NAME' ([string]$secrets.db.name)),
        (Dotenv-Line 'DB_USER' ([string]$secrets.db.user)),
        (Dotenv-Line 'DB_PASSWORD' ([string]$secrets.db.password))
    )
}
Write-Utf8 (Join-Path $backendStage '.env') ($envLines -join "`n")
Write-Utf8 (Join-Path $frontendStage '.env.production') "VITE_API_BASE_URL=same-origin`n"

Push-Location $backendStage
try {
    & $pythonExe -m venv .venv; Assert-Exit 'Create Python environment'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -m pip install -r requirements.txt; Assert-Exit 'Install backend dependencies'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from app.core.config import settings; assert settings.DB_DRIVER == '$dbDriver'; print('Database configuration accepted')"
    Assert-Exit 'Validate backend database configuration'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from sqlalchemy import text; from app.core.database import engine; connection=engine.connect(); print(connection.execute(text('SELECT 1')).scalar()); connection.close()"
    Assert-Exit 'Connect to selected database'
    & (Join-Path $backendStage '.venv\Scripts\python.exe') -c "from app.main import app; print('Backend application import passed')"
    Assert-Exit 'Import backend application'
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
    Assert-PortsAvailable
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
    Ensure-Service $caddyService $installedScript '-Mode Caddy'
    Start-Service -Name $backendService
    Wait-Health "http://127.0.0.1:$($config.BackendPort)/health"
    Start-Service -Name $frontendService
    Wait-Health "http://127.0.0.1:$($config.FrontendPort)/"
    Start-Service -Name $caddyService
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)$($config.ApiPrefix)/health"
    Wait-Health "http://127.0.0.1:$($config.CaddyPort)/"
    Wait-Health "http://127.0.0.1:$($config.CaddyAdminPort)/config/"
    if ($null -ne $oldCaddyfile) { Write-Utf8 (Join-Path $backup 'Caddyfile') $oldCaddyfile }
    Save-DeploymentState @{ Current=$release; Previous=$(if ($priorState) { $priorState.Current } else { $null }); PreviousBackup=$(if ($priorState) { $backup } else { $null }); LastVersion=$release.Version }
    Write-Host "Global deployment version: V$($release.Version)" -ForegroundColor Green
    # Retire only after successful health checks. Keep rollback service registration until then.
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) {
        & sc.exe delete $workerService | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "Retired patrol worker is stopped but could not be unregistered: $workerService" }
    }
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
