#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun, [switch]$Status, [switch]$Configure, [switch]$ConfigureSecrets, [switch]$NonInteractive,
    [ValidateSet('production','development')][string]$Environment,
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
        & $python -m uvicorn app.main:app --host 127.0.0.1 --port $Port --no-use-colors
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
function Get-DeploymentConfig {
    $path = Join-Path $PSScriptRoot 'deploy.config.json'
    if (-not (Test-Path -LiteralPath $path)) { throw 'Missing deploy.config.json; copy one object from the example first' }
    $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if ($cfg.PSObject.Properties['production'] -or $cfg.PSObject.Properties['development']) { throw 'Old nested config: back it up and retain only the desired environment object as deploy.config.json' }
    if ($cfg.Environment -notin @('production','development')) { throw 'Set Environment to production or development in deploy.config.json' }
    foreach ($key in @('FrontendRepo','FrontendBranch','BackendRepo','BackendBranch','InstallRoot','MediaStoragePath','ApiPrefix','FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')) {
        if (-not $cfg.PSObject.Properties[$key]) { throw "Missing configuration property: $key" }
        if (-not [string]$cfg.$key) { throw "Missing configuration value: $key" }
    }
    return $cfg
}
function Save-DeploymentConfig($cfg) {
    $cfg.PSObject.Properties.Remove('FrontendPublicUrl')
    Save-LocalJson (Join-Path $PSScriptRoot 'deploy.config.json') $cfg
}
function Resolve-FrontendOrigin($cfg, [switch]$Prompt) {
    $origin = ''
    $runtimePath = Join-Path $cfg.InstallRoot 'runtime.config.json'
    if (Test-Path -LiteralPath $runtimePath) {
        $installed = Get-Content -LiteralPath $runtimePath -Raw | ConvertFrom-Json
        $origin = [string]$installed.FrontendOrigin
    }
    if (-not $origin) {
        $envPath = Join-Path $cfg.InstallRoot 'backend\.env'
        if (Test-Path -LiteralPath $envPath) {
            $lines = @(Get-Content -LiteralPath $envPath | Where-Object { $_ -match '^\s*FRONTEND_ORIGIN\s*=' })
            if ($lines.Count -gt 1) { throw 'Multiple FRONTEND_ORIGIN values in installed backend .env; inspect before deploying' }
            if ($lines.Count -eq 1) { $origin = ($lines[0] -replace '^\s*FRONTEND_ORIGIN\s*=\s*','').Trim().Trim('"').Trim("'") }
        }
    }
    if (-not $origin) { $origin = [string]$cfg.FrontendPublicUrl } # Legacy config migration only.
    if (-not $origin) { $origin = "http://$([System.Net.Dns]::GetHostName()):$($cfg.CaddyPort)" }
    if ($Prompt) { $origin = Read-Setting 'Browser URL (Enter keeps detected or installed value)' $origin -Required }
    $origin = $origin.Trim().TrimEnd('/')
    $uri = $null
    if (-not [Uri]::TryCreate($origin, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin @('http','https') -or $uri.AbsolutePath -ne '/' -or $uri.Query -or $uri.Fragment -or $uri.UserInfo -or $uri.IsLoopback) { throw 'Browser URL must be a reachable HTTP(S) origin, without credentials, path, query or fragment' }
    return $uri.GetLeftPart([UriPartial]::Authority)
}
function Assert-ConfigIsolation($candidate) {
    $keys = @('FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')
    $ports = @($keys | ForEach-Object { [int]$candidate.$_ })
    if (@($ports | Select-Object -Unique).Count -ne 4 -or @($ports | Where-Object { $_ -lt 1 -or $_ -gt 65535 }).Count -gt 0) { throw 'Ports must be valid and distinct' }
    $root = [IO.Path]::GetFullPath([string]$candidate.InstallRoot).TrimEnd('\')
    $media = [IO.Path]::GetFullPath([string]$candidate.MediaStoragePath).TrimEnd('\')
    if ($root -eq $media -or $root.StartsWith($media+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Image storage cannot contain the installation root' }
    $otherPrefix = if ($candidate.Environment -eq 'development') { 'ess-ta' } else { 'ess-ta-dev' }
    if (@(Get-Service -Name @("$otherPrefix-backend","$otherPrefix-frontend","$otherPrefix-caddy","$otherPrefix-report-worker") -ErrorAction SilentlyContinue).Count) { throw 'Other attendance environment services exist on this machine. Back up and reconcile the existing installation before changing environments.' }
}
function Select-InstallDrive($cfg, [string]$envName) {
    $drives = @(Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -match '^[A-Z]($cfg, [string]$path, [string]$envName) {
    Write-Host "Configure $envName (Enter keeps current values)" -ForegroundColor Cyan
    foreach ($key in @('FrontendRepo','FrontendBranch','BackendRepo','BackendBranch')) { $cfg.$key = Read-Setting $key ([string]$cfg.$key) -Required }
    $oldRoot = [string]$cfg.InstallRoot
    $cfg.InstallRoot = Read-Setting 'Install root' $oldRoot -Required
    $defaultMedia = [string]$cfg.MediaStoragePath
    if ($cfg.InstallRoot -ne $oldRoot -and $defaultMedia -eq (Join-Path $oldRoot 'at_image')) { $defaultMedia = Join-Path $cfg.InstallRoot 'at_image' }
    $cfg.MediaStoragePath = Read-Setting 'Image storage' $defaultMedia -Required
    foreach ($key in @('FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')) { $cfg.$key = [int](Read-Setting $key ([string]$cfg.$key) -Required) }
    Assert-ConfigIsolation $cfg
    Save-DeploymentConfig $cfg
    Write-Host "Configuration saved: $path" -ForegroundColor Green
}
function Initialize-DeploymentSecrets([string]$path, [string]$envName, [switch]$Edit, [switch]$NoPrompt) {
    if (-not (Test-Path -LiteralPath $path)) { throw 'Missing deploy.secrets.json; copy the secrets example first' }
    $section = Get-Content $path -Raw | ConvertFrom-Json
    if ($section.PSObject.Properties['production'] -or $section.PSObject.Properties['development']) { throw 'Old nested secrets format detected. Copy your chosen credentials into the new flat deploy.secrets.json structure; original file has not been changed.' }
    if ($section.PSObject.Properties['SmtpHost'] -or $section.PSObject.Properties['SmtpPort'] -or $section.PSObject.Properties['SmtpUser'] -or $section.PSObject.Properties['SmtpPassword'] -or $section.PSObject.Properties['EmailFrom']) { throw 'Old SMTP format: back up deploy.secrets.json and move SMTP values into the smtp object; move DatabaseName from deploy.config.json into db.name' }
    $valid = $section -and $section.db -and [int]$section.db.port -ge 1 -and [int]$section.db.port -le 65535
    if ($valid) { foreach ($key in @('host','name','user','password')) { if (-not $section.db.$key -or $section.db.$key -match '^REPLACE_') { $valid = $false } } }
    if ($valid -and -not $Edit) { return }
    if ($NoPrompt) { throw "Missing or incomplete $envName credentials in deploy.secrets.json; run with -ConfigureSecrets first" }
    if (-not $section) { throw 'Invalid deploy.secrets.json' }
    if (-not $section.db) { $section | Add-Member -NotePropertyName db -NotePropertyValue ([pscustomobject]@{host='';port=3306;name='';user='';password=''}) -Force }
    Write-Host "Configure $envName database and secrets (Enter keeps saved values)" -ForegroundColor Cyan
    foreach ($key in @('host','port','name','user')) {
        $old = [string]$section.db.$key
        if ($old -match '^REPLACE_') { $old = '' }
        $section.db | Add-Member -NotePropertyName $key -NotePropertyValue (Read-Setting "Database $key" $old -Required) -Force
    }
    $section.db.port = [int]$section.db.port
    if ($section.db.port -lt 1 -or $section.db.port -gt 65535) { throw 'Invalid database port' }
    $section.db | Add-Member -NotePropertyName password -NotePropertyValue (Read-Setting 'Database password' ([string]$section.db.password) -Secret -Required) -Force
    if (-not $section.smtp) { $section | Add-Member -NotePropertyName smtp -NotePropertyValue ([pscustomobject]@{host='smtp.gmail.com';port=587;user='';pass='';from=''}) -Force }
    foreach ($key in @('host','port','user','pass','from')) {
        $old = [string]$section.smtp.$key
        if ($old -match '^REPLACE_') { $old = '' }
        $v = if ($key -eq 'pass') { Read-Setting 'SMTP password' $old -Secret } else { Read-Setting "SMTP $key" $old }
        if ($key -eq 'port') { $v = [int]$v }
        $section.smtp | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
    }
    # Retain a legacy JWT value in an existing local secrets file until deployment can migrate it.
    Save-LocalJson $path $section
    Write-Host 'Secrets saved locally (values hidden).' -ForegroundColor Green
}
function Invoke-MenuChild([string]$envName, [string[]]$arguments) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Environment $envName @arguments
    if ($LASTEXITCODE -ne 0) { Write-Warning "Operation returned exit code $LASTEXITCODE" }
}

function Test-SystemPrerequisites {
    Write-Host ''
    Write-Host 'STEP 1: Check prerequisites' -ForegroundColor Cyan
    $missing = @()
    foreach ($tool in @('git','python','node.exe','npm.cmd','servy-cli','robocopy.exe')) {
        $cmd = Get-Command $tool -ErrorAction SilentlyContinue
        if ($cmd) { Write-Host "[OK] $tool" -ForegroundColor Green }
        else { Write-Warning "[MISSING] $tool"; $missing += $tool }
    }
    if ($missing.Count) { throw "Missing prerequisites: $($missing -join ', '). Install them and retry." }
}
function Show-Preflight($cfg, [string]$envName, [switch]$RequireReady) {
    Write-Host ''
    Write-Host "Preflight: $envName" -ForegroundColor Cyan
    Write-Host "Install root: $($cfg.InstallRoot)"
    Write-Host "Image storage: $($cfg.MediaStoragePath)"
    Write-Host "Branches: $($cfg.FrontendBranch) / $($cfg.BackendBranch)"
    $missing = @()
    $drive = [IO.Path]::GetPathRoot([string]$cfg.InstallRoot)
    if (-not $drive -or -not (Test-Path -LiteralPath $drive)) { Write-Warning "[MISSING] Install drive $drive"; $missing += 'install drive' }
    else { Write-Host "[OK] Install drive $drive" -ForegroundColor Green }
    $mediaDrive = [IO.Path]::GetPathRoot([string]$cfg.MediaStoragePath)
    if (-not $mediaDrive -or -not (Test-Path -LiteralPath $mediaDrive)) { Write-Warning "[MISSING] Image storage drive $mediaDrive"; $missing += 'image storage drive' }
    else { Write-Host "[OK] Image storage drive $mediaDrive" -ForegroundColor Green }
    $prefix = if ($envName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    foreach ($suffix in @('backend','frontend','caddy')) {
        $name = "$prefix-$suffix"
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        $state = if ($svc) { $svc.Status } else { 'Not installed' }
        Write-Host "$name : $state"
    }
    foreach ($key in @('FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')) {
        $port = [int]$cfg.$key
        $listeners = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
        $state = if ($listeners.Count) { 'IN USE - verify owner before deployment' } else { 'No TCP listener detected' }
        Write-Host "$key $port : $state"
    }
    if ($RequireReady -and $missing.Count) { throw "Missing prerequisites: $($missing -join ', '). Install them and retry." }
}

function Show-DeploymentMenu([string]$initialEnvironment) {
    while ($true) {
        $summary = Get-DeploymentConfig
        $chosen = [string]$summary.Environment
        Write-Host ''
        Write-Host "ESS Attendance Deployment [$chosen]" -ForegroundColor Cyan
        Write-Host "Install root: $($summary.InstallRoot)"
        Write-Host "Browser URL: $(Resolve-FrontendOrigin $summary)"
        Write-Host "Image storage: $($summary.MediaStoragePath)"
        Write-Host '1. Install / Update'
        Write-Host '2. Update configuration'
        Write-Host '3. Update database / secrets'
        Write-Host '4. Service status'
        Write-Host '5. Start services'
        Write-Host '6. Stop services'
        Write-Host '7. Restart services'
        Write-Host '8. Dry run'
        Write-Host '9. Open active configuration (edit Environment and values)'
        Write-Host '10. Check prerequisites and installation status'
        Write-Host 'Q. Exit'
        $choice = Read-Host 'Select option'
        try {
            switch ($choice) {
                '1' { Invoke-MenuChild $chosen @() }
                '10' { Show-Preflight $summary $chosen }
                '2' { Invoke-MenuChild $chosen @('-Configure') }
                '3' { Invoke-MenuChild $chosen @('-ConfigureSecrets') }
                '4' { Invoke-MenuChild $chosen @('-Status') }
                '8' { Invoke-MenuChild $chosen @('-DryRun') }
                '9' { Start-Process notepad.exe -ArgumentList ('"' + (Join-Path $PSScriptRoot 'deploy.config.json') + '"') -Wait }
                { $_ -in @('5','6','7') } {
                    $prefix = if ($chosen -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
                    $names = @("$prefix-backend","$prefix-frontend","$prefix-caddy")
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
$here = $PSScriptRoot
$configPath = Join-Path $here 'deploy.config.json'
$secretsPath = Join-Path $here 'deploy.secrets.json'
$config = Get-DeploymentConfig
$explicitEnvironment = $PSBoundParameters.ContainsKey('Environment')
if ($explicitEnvironment -and $Environment -ne $config.Environment) { throw 'Environment argument does not match deploy.config.json; edit the configuration first' }
$Environment = [string]$config.Environment
if (-not $explicitEnvironment -and -not ($DryRun -or $Status -or $Configure -or $ConfigureSecrets -or $NonInteractive)) {
    Test-SystemPrerequisites
    Show-DeploymentMenu $Environment
    return
}

if (($DryRun -or $Status) -and ($Configure -or $ConfigureSecrets)) { throw 'Do not combine configuration changes with DryRun or Status' }
if ($NonInteractive -and ($Configure -or $ConfigureSecrets)) { throw 'Configuration requires interactive input' }
if ($Configure) { Edit-DeploymentConfig $config $configPath $Environment; return }
if ($ConfigureSecrets) { Initialize-DeploymentSecrets $secretsPath $Environment -Edit -NoPrompt:$NonInteractive; return }
if (-not ($DryRun -or $Status)) {
    Test-SystemPrerequisites
    Write-Host "STEP 2: Environment selected: $Environment" -ForegroundColor Cyan
    Write-Host 'STEP 3: Installation root' -ForegroundColor Cyan
    if (-not $NonInteractive) { if (-not (Select-InstallDrive $config $Environment)) { Write-Host 'Cancelled.'; return } }
    Write-Host "Install path from configuration: $($config.InstallRoot)"
    Assert-ConfigIsolation $config
    Show-Preflight $config $Environment -RequireReady
    $frontendOrigin = Resolve-FrontendOrigin $config -Prompt:(-not $NonInteractive)
    Write-Host 'STEP 4: Confirm database and secrets' -ForegroundColor Cyan
    Write-Host "Secrets file: $secretsPath (values hidden)"
    if (-not $NonInteractive) {
        Show-SecretsSummary $secretsPath
        $editSecrets = Read-Host 'Are the saved database and SMTP settings correct? (Y = use saved, N = edit, Q = cancel)'
        if ($editSecrets -eq 'q') { Write-Host 'Cancelled.'; return }
        while ($editSecrets -notin @('y','n','q')) { $editSecrets = Read-Host 'Enter Y, N or Q' }
        if ($editSecrets -eq 'q') { Write-Host 'Cancelled.'; return }
        Initialize-DeploymentSecrets $secretsPath $Environment -Edit:($editSecrets -eq 'n')
    } else {
        Initialize-DeploymentSecrets $secretsPath $Environment -NoPrompt
    }
    $review = Get-Content $secretsPath -Raw | ConvertFrom-Json
    $selected = $review
    Write-Host "Environment: $Environment"
    Write-Host "Install root: $($config.InstallRoot)"
    Write-Host "Public URL: $frontendOrigin"
    Write-Host "Image storage: $($config.MediaStoragePath)"
    Show-SecretsSummary $secretsPath
    Write-Host 'Signing keys: automatically managed'
    if (-not $NonInteractive) {
        $confirm = Read-Host 'Confirm these settings and continue installation? (y/N)'
        if ($confirm -ne 'y') { Write-Host 'Cancelled. No application or service changes made. Saved secrets retained.'; return }
    }
    if (-not $NonInteractive) { Save-DeploymentConfig $config }
    Write-Host 'STEP 5: Install / Update' -ForegroundColor Cyan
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
    Get-Service -Name @($frontendService,$backendService,$caddyService) -ErrorAction SilentlyContinue
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) { Write-Warning "Legacy worker remains registered: $workerService (retired on successful deployment)" }
    foreach ($url in @("http://127.0.0.1:$($config.FrontendPort)/", "http://127.0.0.1:$($config.BackendPort)/health", "http://127.0.0.1:$($config.CaddyPort)/api/health", "http://127.0.0.1:$($config.CaddyPort)/", "http://127.0.0.1:$($config.CaddyAdminPort)/config/")) {
        try { Write-Host "$url : $((Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5).StatusCode)" } catch { Write-Warning "$url : unavailable" }
    }
    return
}
if ($config.ApiPrefix -ne '/api') { throw 'Attendance backend requires ApiPrefix /api' }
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
if ($DryRun) { $frontendOrigin = Resolve-FrontendOrigin $config }
Write-Host "Public origin: $frontendOrigin"
Write-Host "Frontend: 127.0.0.1:$($config.FrontendPort)"
Write-Host "API: 127.0.0.1:$($config.BackendPort); Caddy: :$($config.CaddyPort); Admin: 127.0.0.1:$($config.CaddyAdminPort)"
Write-Host 'Database: external MySQL service (connection read from deploy.secrets.json)'
if ($DryRun) {
    Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
    Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
    Write-Host 'Dry run completed; no files, services, or database were changed.'
    exit 0
}

$secrets = Get-Content $secretsPath -Raw | ConvertFrom-Json
if (-not $secrets.db -or [string]$secrets.db.host -match '^REPLACE_|^$' -or [string]$secrets.db.name -match '^REPLACE_|^$' -or [string]$secrets.db.user -match '^REPLACE_|^$' -or [string]$secrets.db.password -match '^REPLACE_|^$' -or [int]$secrets.db.port -lt 1 -or [int]$secrets.db.port -gt 65535) {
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

# Preserve the installed backend's effective JWT signing key on updates.
# The generated key is persisted in backend\.env and included in normal backend backups.
$jwtKey = $null
$installedEnv = Join-Path $backend '.env'
if (Test-Path -LiteralPath $installedEnv) {
    $jwtLines = @(Get-Content -LiteralPath $installedEnv | Where-Object { $_ -match '^\s*JWT_SECRET_KEY\s*=' })
    if ($jwtLines.Count -ne 1) { throw 'Cannot safely preserve JWT key: existing backend .env must contain exactly one JWT_SECRET_KEY. Inspect it locally before updating.' }
    $rawKey = ($jwtLines[0] -replace '^\s*JWT_SECRET_KEY\s*=\s*','').Trim()
    # Preserve the existing dotenv assignment verbatim, including quoting/escaping.
    if (-not $rawKey -or $rawKey -in @('""',"''") -or $rawKey -match 'REPLACE_|change_this_secret_key') { throw 'Existing JWT key is empty or a placeholder; repair the existing backend .env before updating.' }
    $jwtLine = $jwtLines[0]
} else {
    if (Test-Path -LiteralPath $backend) { throw 'Existing backend has no .env; restore its JWT key from backup before updating.' }
    # Compatibility for users migrating an older local secrets file on first install.
    $legacy = [string]$secrets.JwtSecretKey
    if ($legacy.Length -ge 32 -and $legacy -notmatch '^REPLACE_') { $jwtKey = $legacy }
    else { $jwtKey = New-SecretKey }
    $jwtLine = Dotenv-Line 'JWT_SECRET_KEY' $jwtKey
}

# SMTP is optional; template placeholders must not become live credentials.
$smtp = @{}
foreach ($key in @('host','user','pass','from')) {
    $value = [string]$secrets.smtp.$key
    $smtp[$key] = if ($value -match '^REPLACE_') { '' } else { $value }
}
$smtpPort = if ($secrets.smtp.port) { [int]$secrets.smtp.port } else { 587 }
if ($smtpPort -lt 1 -or $smtpPort -gt 65535) { throw 'Invalid smtp.port in deploy.secrets.json' }
if (-not $smtp.user -and -not $smtp.pass -and -not $smtp.from) { $smtp.host = '' }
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
    (Dotenv-Line 'FRONTEND_ORIGIN' ([string]$frontendOrigin)),
    (Dotenv-Line 'FRONTEND_URL' ([string]$frontendOrigin)),
    $jwtLine,
    (Dotenv-Line 'SMTP_HOST' ([string]$smtp.host)),
    "SMTP_PORT=$smtpPort",
    (Dotenv-Line 'SMTP_USER' ([string]$smtp.user)),
    (Dotenv-Line 'SMTP_PASS' ([string]$smtp.pass)),
    (Dotenv-Line 'EMAIL_FROM' ([string]$smtp.from)),
    (Dotenv-Line 'REPORT_EXPORT_ROOT' (Join-Path $installRoot 'exports'))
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
    $runtimeConfig = @{ FrontendPort = [int]$config.FrontendPort; BackendPort = [int]$config.BackendPort; NodeExe = $nodeExe; FrontendOrigin = $frontendOrigin }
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
    # Retire the obsolete worker only after the replacement deployment is healthy.
    # Keep its files, database and exports. Before this point rollback can restore the prior service.
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) {
        try {
            & sc.exe delete $workerService | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-Warning "Retired worker is stopped but could not be unregistered: $workerService" }
            else { Write-Host "Retired worker unregistered: $workerService" -ForegroundColor Green }
        } catch { Write-Warning "Could not unregister retired worker: $workerService" }
    }
    Write-Host "Deployment healthy at $frontendOrigin" -ForegroundColor Green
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
 -and (Test-Path -LiteralPath ($_.Name + ':\')) } | ForEach-Object { $_.Name.ToUpperInvariant() } | Sort-Object)
    $oldRoot = [IO.Path]::GetFullPath([string]$cfg.InstallRoot).TrimEnd('\')
    $oldDrive = [IO.Path]::GetPathRoot($oldRoot)
    $current = $oldDrive.Substring(0,1).ToUpperInvariant()
    Write-Host "Available installation drives: $($drives -join ', ')"
    $choice = (Read-Host "Install drive [$current] (Q to cancel)").Trim().ToUpperInvariant().TrimEnd('\').TrimEnd(':')
    if ($choice -eq 'Q') { return $false }
    if (-not $choice) { $choice = $current }
    if ($choice -notin $drives) { throw "Invalid or unavailable drive: $choice" }
    if ($choice -ne $current) {
        $prefix = if ($envName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
        $services = @(Get-Service -Name @("$prefix-backend","$prefix-frontend","$prefix-caddy","$prefix-report-worker") -ErrorAction SilentlyContinue)
        if ($services.Count -or (Test-Path -LiteralPath $oldRoot)) { throw 'Existing installation or service detected; changing the installation drive requires manual migration.' }
        $relative = $oldRoot.Substring($oldDrive.Length)
        $newRoot = Join-Path ($choice + ':\') $relative
        if (Test-Path -LiteralPath $newRoot) { throw 'Target installation directory already exists; inspect it before changing drives.' }
        $cfg.InstallRoot = $newRoot
    }
    Write-Host "Selected install root: $($cfg.InstallRoot)" -ForegroundColor Green
    Write-Host "Image storage (unchanged): $($cfg.MediaStoragePath)"
    return $true
}
function Show-SecretsSummary([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { throw 'Missing deploy.secrets.json' }
    $values = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Write-Host 'Database / SMTP settings (passwords hidden)' -ForegroundColor Cyan
    Write-Host "Database host: $($values.db.host)"
    Write-Host "Database port: $($values.db.port)"
    Write-Host "Database name: $($values.db.name)"
    Write-Host "Database user: $($values.db.user)"
    $dbPassState = if ($values.db.password -and $values.db.password -notmatch '^REPLACE_') { '[SET]' } else { '[NOT SET]' }
    Write-Host "Database password: $dbPassState"
    Write-Host "SMTP host: $($values.smtp.host)"
    Write-Host "SMTP port: $($values.smtp.port)"
    Write-Host "SMTP user: $($values.smtp.user)"
    Write-Host "SMTP from: $($values.smtp.from)"
    $smtpPassState = if ($values.smtp.pass -and $values.smtp.pass -notmatch '^REPLACE_') { '[SET]' } else { '[NOT SET]' }
    Write-Host "SMTP password: $smtpPassState"
}
function Edit-DeploymentConfig($cfg, [string]$path, [string]$envName) {
    Write-Host "Configure $envName (Enter keeps current values)" -ForegroundColor Cyan
    foreach ($key in @('FrontendRepo','FrontendBranch','BackendRepo','BackendBranch')) { $cfg.$key = Read-Setting $key ([string]$cfg.$key) -Required }
    $oldRoot = [string]$cfg.InstallRoot
    $cfg.InstallRoot = Read-Setting 'Install root' $oldRoot -Required
    $defaultMedia = [string]$cfg.MediaStoragePath
    if ($cfg.InstallRoot -ne $oldRoot -and $defaultMedia -eq (Join-Path $oldRoot 'at_image')) { $defaultMedia = Join-Path $cfg.InstallRoot 'at_image' }
    $cfg.MediaStoragePath = Read-Setting 'Image storage' $defaultMedia -Required
    foreach ($key in @('FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')) { $cfg.$key = [int](Read-Setting $key ([string]$cfg.$key) -Required) }
    Assert-ConfigIsolation $cfg
    Save-DeploymentConfig $cfg
    Write-Host "Configuration saved: $path" -ForegroundColor Green
}
function Initialize-DeploymentSecrets([string]$path, [string]$envName, [switch]$Edit, [switch]$NoPrompt) {
    if (-not (Test-Path -LiteralPath $path)) { throw 'Missing deploy.secrets.json; copy the secrets example first' }
    $section = Get-Content $path -Raw | ConvertFrom-Json
    if ($section.PSObject.Properties['production'] -or $section.PSObject.Properties['development']) { throw 'Old nested secrets format detected. Copy your chosen credentials into the new flat deploy.secrets.json structure; original file has not been changed.' }
    if ($section.PSObject.Properties['SmtpHost'] -or $section.PSObject.Properties['SmtpPort'] -or $section.PSObject.Properties['SmtpUser'] -or $section.PSObject.Properties['SmtpPassword'] -or $section.PSObject.Properties['EmailFrom']) { throw 'Old SMTP format: back up deploy.secrets.json and move SMTP values into the smtp object; move DatabaseName from deploy.config.json into db.name' }
    $valid = $section -and $section.db -and [int]$section.db.port -ge 1 -and [int]$section.db.port -le 65535
    if ($valid) { foreach ($key in @('host','name','user','password')) { if (-not $section.db.$key -or $section.db.$key -match '^REPLACE_') { $valid = $false } } }
    if ($valid -and -not $Edit) { return }
    if ($NoPrompt) { throw "Missing or incomplete $envName credentials in deploy.secrets.json; run with -ConfigureSecrets first" }
    if (-not $section) { throw 'Invalid deploy.secrets.json' }
    if (-not $section.db) { $section | Add-Member -NotePropertyName db -NotePropertyValue ([pscustomobject]@{host='';port=3306;name='';user='';password=''}) -Force }
    Write-Host "Configure $envName database and secrets (Enter keeps saved values)" -ForegroundColor Cyan
    foreach ($key in @('host','port','name','user')) {
        $old = [string]$section.db.$key
        if ($old -match '^REPLACE_') { $old = '' }
        $section.db | Add-Member -NotePropertyName $key -NotePropertyValue (Read-Setting "Database $key" $old -Required) -Force
    }
    $section.db.port = [int]$section.db.port
    if ($section.db.port -lt 1 -or $section.db.port -gt 65535) { throw 'Invalid database port' }
    $section.db | Add-Member -NotePropertyName password -NotePropertyValue (Read-Setting 'Database password' ([string]$section.db.password) -Secret -Required) -Force
    if (-not $section.smtp) { $section | Add-Member -NotePropertyName smtp -NotePropertyValue ([pscustomobject]@{host='smtp.gmail.com';port=587;user='';pass='';from=''}) -Force }
    foreach ($key in @('host','port','user','pass','from')) {
        $old = [string]$section.smtp.$key
        if ($old -match '^REPLACE_') { $old = '' }
        $v = if ($key -eq 'pass') { Read-Setting 'SMTP password' $old -Secret } else { Read-Setting "SMTP $key" $old }
        if ($key -eq 'port') { $v = [int]$v }
        $section.smtp | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
    }
    # Retain a legacy JWT value in an existing local secrets file until deployment can migrate it.
    Save-LocalJson $path $section
    Write-Host 'Secrets saved locally (values hidden).' -ForegroundColor Green
}
function Invoke-MenuChild([string]$envName, [string[]]$arguments) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Environment $envName @arguments
    if ($LASTEXITCODE -ne 0) { Write-Warning "Operation returned exit code $LASTEXITCODE" }
}

function Test-SystemPrerequisites {
    Write-Host ''
    Write-Host 'STEP 1: Check prerequisites' -ForegroundColor Cyan
    $missing = @()
    foreach ($tool in @('git','python','node.exe','npm.cmd','servy-cli','robocopy.exe')) {
        $cmd = Get-Command $tool -ErrorAction SilentlyContinue
        if ($cmd) { Write-Host "[OK] $tool" -ForegroundColor Green }
        else { Write-Warning "[MISSING] $tool"; $missing += $tool }
    }
    if ($missing.Count) { throw "Missing prerequisites: $($missing -join ', '). Install them and retry." }
}
function Show-Preflight($cfg, [string]$envName, [switch]$RequireReady) {
    Write-Host ''
    Write-Host "Preflight: $envName" -ForegroundColor Cyan
    Write-Host "Install root: $($cfg.InstallRoot)"
    Write-Host "Image storage: $($cfg.MediaStoragePath)"
    Write-Host "Branches: $($cfg.FrontendBranch) / $($cfg.BackendBranch)"
    $missing = @()
    $drive = [IO.Path]::GetPathRoot([string]$cfg.InstallRoot)
    if (-not $drive -or -not (Test-Path -LiteralPath $drive)) { Write-Warning "[MISSING] Install drive $drive"; $missing += 'install drive' }
    else { Write-Host "[OK] Install drive $drive" -ForegroundColor Green }
    $mediaDrive = [IO.Path]::GetPathRoot([string]$cfg.MediaStoragePath)
    if (-not $mediaDrive -or -not (Test-Path -LiteralPath $mediaDrive)) { Write-Warning "[MISSING] Image storage drive $mediaDrive"; $missing += 'image storage drive' }
    else { Write-Host "[OK] Image storage drive $mediaDrive" -ForegroundColor Green }
    $prefix = if ($envName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    foreach ($suffix in @('backend','frontend','caddy')) {
        $name = "$prefix-$suffix"
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        $state = if ($svc) { $svc.Status } else { 'Not installed' }
        Write-Host "$name : $state"
    }
    foreach ($key in @('FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')) {
        $port = [int]$cfg.$key
        $listeners = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)
        $state = if ($listeners.Count) { 'IN USE - verify owner before deployment' } else { 'No TCP listener detected' }
        Write-Host "$key $port : $state"
    }
    if ($RequireReady -and $missing.Count) { throw "Missing prerequisites: $($missing -join ', '). Install them and retry." }
}

function Show-DeploymentMenu([string]$initialEnvironment) {
    while ($true) {
        $summary = Get-DeploymentConfig
        $chosen = [string]$summary.Environment
        Write-Host ''
        Write-Host "ESS Attendance Deployment [$chosen]" -ForegroundColor Cyan
        Write-Host "Install root: $($summary.InstallRoot)"
        Write-Host "Browser URL: $(Resolve-FrontendOrigin $summary)"
        Write-Host '1. Install / Update'
        Write-Host '2. Update configuration'
        Write-Host '3. Update database / secrets'
        Write-Host '4. Service status'
        Write-Host '5. Start services'
        Write-Host '6. Stop services'
        Write-Host '7. Restart services'
        Write-Host '8. Dry run'
        Write-Host '9. Open active configuration (edit Environment and values)'
        Write-Host '10. Check prerequisites and installation status'
        Write-Host 'Q. Exit'
        $choice = Read-Host 'Select option'
        try {
            switch ($choice) {
                '1' { Invoke-MenuChild $chosen @() }
                '10' { Show-Preflight $summary $chosen }
                '2' { Invoke-MenuChild $chosen @('-Configure') }
                '3' { Invoke-MenuChild $chosen @('-ConfigureSecrets') }
                '4' { Invoke-MenuChild $chosen @('-Status') }
                '8' { Invoke-MenuChild $chosen @('-DryRun') }
                '9' { Start-Process notepad.exe -ArgumentList ('"' + (Join-Path $PSScriptRoot 'deploy.config.json') + '"') -Wait }
                { $_ -in @('5','6','7') } {
                    $prefix = if ($chosen -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
                    $names = @("$prefix-backend","$prefix-frontend","$prefix-caddy")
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
$here = $PSScriptRoot
$configPath = Join-Path $here 'deploy.config.json'
$secretsPath = Join-Path $here 'deploy.secrets.json'
$config = Get-DeploymentConfig
$explicitEnvironment = $PSBoundParameters.ContainsKey('Environment')
if ($explicitEnvironment -and $Environment -ne $config.Environment) { throw 'Environment argument does not match deploy.config.json; edit the configuration first' }
$Environment = [string]$config.Environment
if (-not $explicitEnvironment -and -not ($DryRun -or $Status -or $Configure -or $ConfigureSecrets -or $NonInteractive)) {
    Test-SystemPrerequisites
    Show-Preflight $config $Environment
    Show-DeploymentMenu $Environment
    return
}

if (($DryRun -or $Status) -and ($Configure -or $ConfigureSecrets)) { throw 'Do not combine configuration changes with DryRun or Status' }
if ($NonInteractive -and ($Configure -or $ConfigureSecrets)) { throw 'Configuration requires interactive input' }
if ($Configure) { Edit-DeploymentConfig $config $configPath $Environment; return }
if ($ConfigureSecrets) { Initialize-DeploymentSecrets $secretsPath $Environment -Edit -NoPrompt:$NonInteractive; return }
if (-not ($DryRun -or $Status)) {
    Test-SystemPrerequisites
    Write-Host "STEP 2: Environment selected: $Environment" -ForegroundColor Cyan
    Write-Host 'STEP 3: Installation root' -ForegroundColor Cyan
    Write-Host "Install path from configuration: $($config.InstallRoot)"
    Assert-ConfigIsolation $config
    Show-Preflight $config $Environment -RequireReady
    $frontendOrigin = Resolve-FrontendOrigin $config -Prompt:(-not $NonInteractive)
    Write-Host 'STEP 4: Confirm database and secrets' -ForegroundColor Cyan
    Write-Host "Secrets file: $secretsPath (values hidden)"
    if (-not $NonInteractive) {
        $editSecrets = Read-Host 'Update saved database and secrets? (y/N; missing values are prompted automatically)'
        Initialize-DeploymentSecrets $secretsPath $Environment -Edit:($editSecrets -eq 'y')
    } else {
        Initialize-DeploymentSecrets $secretsPath $Environment -NoPrompt
    }
    $review = Get-Content $secretsPath -Raw | ConvertFrom-Json
    $selected = $review
    Write-Host "Environment: $Environment"
    Write-Host "Install root: $($config.InstallRoot)"
    Write-Host "Public URL: $frontendOrigin"
    Write-Host "Database host: $($selected.db.host):$($selected.db.port)"
    Write-Host "Database name: $($selected.db.name)"
    Write-Host "Database user: $($selected.db.user)"
    Write-Host 'Database password and signing keys: hidden'
    if (-not $NonInteractive) {
        $confirm = Read-Host 'Confirm these settings and continue installation? (y/N)'
        if ($confirm -ne 'y') { Write-Host 'Cancelled. No application or service changes made. Saved secrets retained.'; return }
    }
    if (-not $NonInteractive) { Save-DeploymentConfig $config }
    Write-Host 'STEP 5: Install / Update' -ForegroundColor Cyan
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
    Get-Service -Name @($frontendService,$backendService,$caddyService) -ErrorAction SilentlyContinue
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) { Write-Warning "Legacy worker remains registered: $workerService (retired on successful deployment)" }
    foreach ($url in @("http://127.0.0.1:$($config.FrontendPort)/", "http://127.0.0.1:$($config.BackendPort)/health", "http://127.0.0.1:$($config.CaddyPort)/api/health", "http://127.0.0.1:$($config.CaddyPort)/", "http://127.0.0.1:$($config.CaddyAdminPort)/config/")) {
        try { Write-Host "$url : $((Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5).StatusCode)" } catch { Write-Warning "$url : unavailable" }
    }
    return
}
if ($config.ApiPrefix -ne '/api') { throw 'Attendance backend requires ApiPrefix /api' }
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
if ($DryRun) { $frontendOrigin = Resolve-FrontendOrigin $config }
Write-Host "Public origin: $frontendOrigin"
Write-Host "Frontend: 127.0.0.1:$($config.FrontendPort)"
Write-Host "API: 127.0.0.1:$($config.BackendPort); Caddy: :$($config.CaddyPort); Admin: 127.0.0.1:$($config.CaddyAdminPort)"
Write-Host 'Database: external MySQL service (connection read from deploy.secrets.json)'
if ($DryRun) {
    Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource
    Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource
    Write-Host 'Dry run completed; no files, services, or database were changed.'
    exit 0
}

$secrets = Get-Content $secretsPath -Raw | ConvertFrom-Json
if (-not $secrets.db -or [string]$secrets.db.host -match '^REPLACE_|^$' -or [string]$secrets.db.name -match '^REPLACE_|^$' -or [string]$secrets.db.user -match '^REPLACE_|^$' -or [string]$secrets.db.password -match '^REPLACE_|^$' -or [int]$secrets.db.port -lt 1 -or [int]$secrets.db.port -gt 65535) {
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

# Preserve the installed backend's effective JWT signing key on updates.
# The generated key is persisted in backend\.env and included in normal backend backups.
$jwtKey = $null
$installedEnv = Join-Path $backend '.env'
if (Test-Path -LiteralPath $installedEnv) {
    $jwtLines = @(Get-Content -LiteralPath $installedEnv | Where-Object { $_ -match '^\s*JWT_SECRET_KEY\s*=' })
    if ($jwtLines.Count -ne 1) { throw 'Cannot safely preserve JWT key: existing backend .env must contain exactly one JWT_SECRET_KEY. Inspect it locally before updating.' }
    $rawKey = ($jwtLines[0] -replace '^\s*JWT_SECRET_KEY\s*=\s*','').Trim()
    # Preserve the existing dotenv assignment verbatim, including quoting/escaping.
    if (-not $rawKey -or $rawKey -in @('""',"''") -or $rawKey -match 'REPLACE_|change_this_secret_key') { throw 'Existing JWT key is empty or a placeholder; repair the existing backend .env before updating.' }
    $jwtLine = $jwtLines[0]
} else {
    if (Test-Path -LiteralPath $backend) { throw 'Existing backend has no .env; restore its JWT key from backup before updating.' }
    # Compatibility for users migrating an older local secrets file on first install.
    $legacy = [string]$secrets.JwtSecretKey
    if ($legacy.Length -ge 32 -and $legacy -notmatch '^REPLACE_') { $jwtKey = $legacy }
    else { $jwtKey = New-SecretKey }
    $jwtLine = Dotenv-Line 'JWT_SECRET_KEY' $jwtKey
}

# SMTP is optional; template placeholders must not become live credentials.
$smtp = @{}
foreach ($key in @('host','user','pass','from')) {
    $value = [string]$secrets.smtp.$key
    $smtp[$key] = if ($value -match '^REPLACE_') { '' } else { $value }
}
$smtpPort = if ($secrets.smtp.port) { [int]$secrets.smtp.port } else { 587 }
if ($smtpPort -lt 1 -or $smtpPort -gt 65535) { throw 'Invalid smtp.port in deploy.secrets.json' }
if (-not $smtp.user -and -not $smtp.pass -and -not $smtp.from) { $smtp.host = '' }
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
    (Dotenv-Line 'FRONTEND_ORIGIN' ([string]$frontendOrigin)),
    (Dotenv-Line 'FRONTEND_URL' ([string]$frontendOrigin)),
    $jwtLine,
    (Dotenv-Line 'SMTP_HOST' ([string]$smtp.host)),
    "SMTP_PORT=$smtpPort",
    (Dotenv-Line 'SMTP_USER' ([string]$smtp.user)),
    (Dotenv-Line 'SMTP_PASS' ([string]$smtp.pass)),
    (Dotenv-Line 'EMAIL_FROM' ([string]$smtp.from)),
    (Dotenv-Line 'REPORT_EXPORT_ROOT' (Join-Path $installRoot 'exports'))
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
    $runtimeConfig = @{ FrontendPort = [int]$config.FrontendPort; BackendPort = [int]$config.BackendPort; NodeExe = $nodeExe; FrontendOrigin = $frontendOrigin }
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
    # Retire the obsolete worker only after the replacement deployment is healthy.
    # Keep its files, database and exports. Before this point rollback can restore the prior service.
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) {
        try {
            & sc.exe delete $workerService | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-Warning "Retired worker is stopped but could not be unregistered: $workerService" }
            else { Write-Host "Retired worker unregistered: $workerService" -ForegroundColor Green }
        } catch { Write-Warning "Could not unregister retired worker: $workerService" }
    }
    Write-Host "Deployment healthy at $frontendOrigin" -ForegroundColor Green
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
