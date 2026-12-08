#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun, [switch]$Status, [switch]$Configure, [switch]$ConfigureSecrets, [switch]$NonInteractive, [switch]$DriveConfirmed, [switch]$Rollback,
    [ValidateSet('production','development')][string]$Environment,
    [switch]$ApplyRecordedRollback,
    [ValidateSet('Deploy','Frontend','Backend','Caddy')][string]$Mode = 'Deploy')

$ErrorActionPreference = 'Stop'
# Logging defaults are deliberately script-owned: 20 MiB per segment, no deletion.
# Use .NET callbacks (not PowerShell scriptblocks) for asynchronous service pipes.
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Diagnostics;
using System.Threading;
using System.Security.Cryptography;
using System.Globalization;

public static class EssDailyLog {
    private const long MaxBytes = 20L * 1024 * 1024;
    private static readonly Encoding Utf8 = new UTF8Encoding(false);
    public static string Write(string directory, string prefix, string message) {
        Directory.CreateDirectory(directory);
        string day = DateTime.Now.ToString("yyyyMMdd", CultureInfo.InvariantCulture);
        string stem = Path.Combine(directory, prefix + "_" + day);
        byte[] bytes = Utf8.GetBytes(message + Environment.NewLine);
        string key;
        using (SHA256 sha = SHA256.Create()) {
            key = BitConverter.ToString(sha.ComputeHash(Utf8.GetBytes(Path.GetFullPath(stem).ToUpperInvariant()))).Replace("-", "");
        }
        // File sharing also protects against writers in another Windows session.
        using (Mutex mutex = new Mutex(false, "EssAttendanceLog_" + key)) {
            bool acquired = false;
            try {
                try { acquired = mutex.WaitOne(TimeSpan.FromSeconds(30)); }
                catch (AbandonedMutexException) { acquired = true; }
                if (!acquired) throw new IOException("Timed out acquiring daily log lock.");
                for (int segment = 0; ; segment++) {
                    string path = stem + (segment == 0 ? "" : "_" + segment.ToString("D3", CultureInfo.InvariantCulture)) + ".log";
                    for (int retry = 0; ; retry++) {
                        try {
                            using (FileStream fs = new FileStream(path, FileMode.OpenOrCreate, FileAccess.Write, FileShare.Read)) {
                                if (fs.Length > 0 && fs.Length + bytes.Length > MaxBytes) break;
                                fs.Seek(0, SeekOrigin.End);
                                fs.Write(bytes, 0, bytes.Length);
                                return path;
                            }
                        } catch (IOException) {
                            if (retry >= 40) throw;
                            Thread.Sleep(50);
                        }
                    }
                }
            } finally { if (acquired) mutex.ReleaseMutex(); }
        }
    }
    private static string Quote(string value) {
        // Windows command-line escaping: preserve embedded quotes and trailing slashes.
        StringBuilder b = new StringBuilder("\"");
        int slashes = 0;
        foreach (char ch in value) {
            if (ch == '\\') { slashes++; continue; }
            if (ch == '"') { b.Append('\\', slashes * 2 + 1); b.Append('"'); }
            else { b.Append('\\', slashes); b.Append(ch); }
            slashes = 0;
        }
        b.Append('\\', slashes * 2); b.Append('"');
        return b.ToString();
    }
    public static int Run(string file, string[] arguments, string working, string directory, string component) {
        ProcessStartInfo info = new ProcessStartInfo();
        info.FileName = file;
        info.Arguments = String.Join(" ", Array.ConvertAll(arguments, Quote));
        info.WorkingDirectory = working;
        info.UseShellExecute = false;
        info.CreateNoWindow = true;
        info.RedirectStandardOutput = true;
        info.RedirectStandardError = true;
        info.StandardOutputEncoding = Utf8;
        info.StandardErrorEncoding = Utf8;
        using (Process p = new Process()) {
            p.StartInfo = info;
            Exception failure = null;
            object gate = new object();
            Action<string,string> capture = delegate(string stream, string line) {
                if (line == null) return; // EOF, not an empty log.
                try { Write(directory, component + "_" + stream, line); }
                catch (Exception ex) {
                    lock (gate) { if (failure == null) failure = ex; }
                    try { if (!p.HasExited) p.Kill(); } catch { }
                }
            };
            p.OutputDataReceived += delegate(object sender, DataReceivedEventArgs e) { capture("stdout", e.Data); };
            p.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e) { capture("stderr", e.Data); };
            try {
                if (!p.Start()) throw new IOException("Service child did not start.");
                p.BeginOutputReadLine();
                p.BeginErrorReadLine();
                p.WaitForExit(); // Also drains asynchronous stdout/stderr handlers.
                lock (gate) {
                    if (failure != null) throw new IOException("Service log write failed.", failure);
                }
                return p.ExitCode;
            } finally {
                try { if (!p.HasExited) { p.Kill(); p.WaitForExit(); } } catch { }
            }
        }
    }
}
'@ -Language CSharp
# Service modes never execute deployment or read deployment credentials.
if ($Mode -ne 'Deploy') {
    $InstallRoot = $PSScriptRoot
    $component = $Mode.ToLowerInvariant()
    $logs = Join-Path $InstallRoot ("logs\" + $component)
    New-Item -ItemType Directory -Path $logs -Force | Out-Null
    $exitCode = 1
    try {
        [void][EssDailyLog]::Write($logs,($component + "_service"),"$(Get-Date -Format o) START $component")
        $runtime = Get-Content -LiteralPath (Join-Path $InstallRoot 'runtime.config.json') -Raw | ConvertFrom-Json
        switch ($Mode) {
            Frontend {
                $file = [string]$runtime.NodeExe
                $working = Join-Path $InstallRoot 'frontend'
                $arguments = @('serve-frontend.cjs', [string]$runtime.FrontendPort)
            }
            Backend {
                $working = Join-Path $InstallRoot 'backend'
                $file = Join-Path $working '.venv\Scripts\python.exe'
                $arguments = @('-m','uvicorn','app.main:app','--host','127.0.0.1','--port',[string]$runtime.BackendPort,'--no-use-colors')
                if ($runtime.MediaStoragePath) {
                    $env:MEDIA_STORAGE_PATH = [string]$runtime.MediaStoragePath
                }
                $env:PYTHONUNBUFFERED = '1'
            }
            Caddy {
                $working = $InstallRoot
                $file = Join-Path $InstallRoot 'caddy\caddy.exe'
                $arguments = @('run','--config',(Join-Path $InstallRoot 'Caddyfile'),'--adapter','caddyfile')
            }
        }
        $exitCode = [EssDailyLog]::Run($file,[string[]]$arguments,$working,$logs,$component)
    } catch {
        try { [void][EssDailyLog]::Write($logs,($component + "_service"),"$(Get-Date -Format o) ERROR $($_.Exception.Message)") } catch { [Console]::Error.WriteLine($_.Exception.Message) }
    } finally {
        try { [void][EssDailyLog]::Write($logs,($component + "_service"),"$(Get-Date -Format o) EXIT $exitCode") } catch { [Console]::Error.WriteLine($_.Exception.Message); $exitCode = 1 }
    }
    exit $exitCode
}

trap {
    $originalError = $_
    Stop-Spinner
    if ($script:deployLog) {
        Write-DeployLog 'ERROR' $originalError.Exception.Message
        Write-Host "Deployment log: $script:deployLog" -ForegroundColor Yellow
    }
    if (-not $script:reportedDeploymentFailure) { Write-Host ("ERROR: " + $originalError.Exception.Message) -ForegroundColor Red }
    if ($script:verifiedRollbackFailure) { exit 2 }
    exit 1
}
function Get-HealthEndpointName([string]$url, $cfg) {
    $uri = [Uri]$url
    if ($uri.Port -eq [int]$cfg.CaddyAdminPort) { return 'Caddy Admin API (local only)' }
    if ($uri.Port -eq [int]$cfg.CaddyPort) {
        if ($uri.AbsolutePath -eq '/') { return 'Caddy Proxy (user access)' }
        return 'Caddy Proxy (backend API)'
    }
    if ($uri.Port -eq [int]$cfg.FrontendPort) { return 'Frontend (internal)' }
    if ($uri.Port -eq [int]$cfg.BackendPort) { return 'Backend (internal)' }
    return 'Endpoint'
}
function Initialize-DeployLog($cfg) {
    $dir = Join-Path $cfg.InstallRoot 'logs\deployment'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $script:deployLogDir = $dir
    $script:deployRunId = [guid]::NewGuid().ToString('N')
    Write-DeployLog 'START' "Environment: $($cfg.Environment)"
    Write-Host "Deployment log: $script:deployLog" -ForegroundColor Gray
}
function Write-DeployLog([string]$level,[string]$message) {
    if ($script:deployLogDir) {
        $script:deployLog = [EssDailyLog]::Write($script:deployLogDir,'deployment',("[{0}] [{1}] [{2}] {3}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$level,$script:deployRunId,$message))
    }
}
function Start-Spinner([string]$message) {
    if ($NonInteractive -or $DryRun -or [Console]::IsOutputRedirected) { return }
    Stop-Spinner
    $script:spinnerPS = [PowerShell]::Create()
    $null = $script:spinnerPS.AddScript({
        param($label)
        $frames = @('|','/','-','\')
        $i = 0
        while ($true) {
            $line = ("    {0} {1}" -f $frames[$i % 4],$label)
            try {
                $width = [Math]::Max(1,[Console]::BufferWidth - 1)
                if ($line.Length -gt $width) { $line = $line.Substring(0,$width) }
                [Console]::Write(("{0}{1}" -f [char]13,$line))
            } catch { break }
            Start-Sleep -Milliseconds 150
            $i++
        }
    }).AddArgument($message)
    $script:spinnerAsync = $script:spinnerPS.BeginInvoke()
}
function Stop-Spinner {
    if ($null -eq $script:spinnerPS) { return }
    try { $script:spinnerPS.Stop() } catch {}
    try { $script:spinnerPS.Dispose() } catch {}
    $script:spinnerPS = $null
    $script:spinnerAsync = $null
    try {
        $width = [Math]::Max(1, [Console]::BufferWidth - 1)
        [Console]::Write(("{0}{1}{0}" -f [char]13,(' ' * $width)))
        [Console]::WriteLine()
    } catch { Write-Host '' }
}
function Write-Step([string]$message) { Write-Host ""; Write-Host "[*] $message" -ForegroundColor Yellow; Write-DeployLog 'STEP' $message }
function Write-Success([string]$message) { Write-Host "    [OK] $message" -ForegroundColor Green; Write-DeployLog 'OK' $message }
function Invoke-LoggedCommand {
    param([string]$File,[string[]]$Arguments,[string]$Label,[string]$Component='deployment',[int]$MaxExit=0,[switch]$Sensitive)
    $dir = Join-Path (Split-Path $script:deployLogDir -Parent) $Component
    $commandId = [guid]::NewGuid().ToString('N').Substring(0,8)
    $log = [EssDailyLog]::Write($dir,'install',("[{0}] [{1}/{2}] START {3}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$script:deployRunId,$commandId,$Label))
    Write-DeployLog 'STEP' "$Label | $log | command $commandId"
    $tail = New-Object 'System.Collections.Generic.Queue[string]'
    $previousPreference = $ErrorActionPreference
    $code = $null
    Start-Spinner "$Label ..."
    try {
        # Windows PowerShell 5.1 represents native stderr as error records.
        # Capture both streams without treating ordinary npm/git stderr as a failure.
        $ErrorActionPreference = 'Continue'
        & $File @Arguments 2>&1 | ForEach-Object {
            if (-not $Sensitive) {
                $line = [string]$_
                $log = [EssDailyLog]::Write($dir,'install',("[$commandId] $line"))
                $tail.Enqueue($line)
                if ($tail.Count -gt 12) { [void]$tail.Dequeue() }
            }
        }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
        Stop-Spinner
    }
    $log = [EssDailyLog]::Write($dir,'install',("[$commandId] Exit code: $code"))
    if ($null -eq $code -or $code -lt 0 -or $code -gt $MaxExit) {
        Write-DeployLog 'ERROR' "$Label failed (exit $code). Log: $log"
        if (-not $Sensitive) {
            $tail | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkYellow }
        }
        throw "$Label failed (exit $code). Log: $log"
    }
    Write-Success $Label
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
    foreach ($key in @('FrontendRepo','FrontendBranch','BackendRepo','BackendBranch','MediaStoragePath','ApiPrefix','FrontendPort','BackendPort','CaddyPort','CaddyAdminPort')) {
        if (-not $cfg.PSObject.Properties[$key]) { throw "Missing configuration property: $key" }
        if (-not [string]$cfg.$key) { throw "Missing configuration value: $key" }
    }
    $cfg | Add-Member -NotePropertyName InstallRoot -NotePropertyValue (Resolve-InstallRoot $cfg) -Force
    return $cfg
}
function Get-InstallRoots($cfg) {
    $folder = if ($cfg.Environment -eq 'development') { 'Ess_TA_DEV' } else { 'ess_ta' }
    foreach ($drive in @(Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -match '^[A-Z]$' -and (Test-Path -LiteralPath ($_.Name + ':\')) } | Sort-Object Name)) {
        Join-Path ($drive.Name + ':\') ("ESS\" + $folder)
    }
}
function Resolve-InstallRoot($cfg) {
    $roots = @(Get-InstallRoots $cfg)
    if (-not $roots.Count) { throw 'No available filesystem drive.' }
    $prefix = if ($cfg.Environment -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    $services = @(Get-CimInstance Win32_Service -Filter "Name='$prefix-backend' OR Name='$prefix-frontend' OR Name='$prefix-caddy' OR Name='$prefix-report-worker'" -ErrorAction Stop)
    if ($services.Count) {
        # Servy SCM ImagePath identifies the wrapper, not necessarily its child script.
        $matching = @($roots | Where-Object {
            $candidate = $_
            @($services | Where-Object { $_.PathName -notmatch [regex]::Escape((Join-Path $candidate 'deploy.ps1')) }).Count -eq 0
        })
        if ($matching.Count -eq 1) { return $matching[0] }
        $recorded = @($roots | Where-Object {
            $candidate = $_
            try {
                $state = Get-Content -LiteralPath (Join-Path $candidate 'deployment-state.json') -Raw -ErrorAction Stop | ConvertFrom-Json
                $state.current.environment -eq $cfg.Environment -and
                    (Test-Path -LiteralPath (Join-Path $candidate 'deploy.ps1') -PathType Leaf) -and
                    (Test-Path -LiteralPath (Join-Path $candidate 'runtime.config.json') -PathType Leaf) -and
                    (Test-Path -LiteralPath (Join-Path $candidate 'backend')) -and
                    (Test-Path -LiteralPath (Join-Path $candidate 'frontend'))
            } catch { $false }
        })
        if ($recorded.Count -eq 1) { return $recorded[0] }
        throw 'Existing services do not identify one supported installation root and no unique recorded deployment was found; inspect service registrations before deployment.'
    }
    $healthy = @($roots | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'deployment-state.json') })
    if ($healthy.Count -gt 1) { throw 'Multiple recorded deployments found. Reconcile them before continuing.' }
    if ($healthy.Count -eq 1) { return $healthy[0] }
    $selectionPath = Join-Path $PSScriptRoot (".install-root-" + $cfg.Environment + ".local.json")
    if (Test-Path -LiteralPath $selectionPath) {
        $saved = Get-Content -LiteralPath $selectionPath -Raw | ConvertFrom-Json
        if ([string]$saved.InstallRoot -in $roots) { return [string]$saved.InstallRoot }
    }
    if ([string]$cfg.InstallRoot -in $roots) { return [string]$cfg.InstallRoot }
    $default = @($roots | Where-Object { $_ -match '^C:' })
    if ($default.Count) { return $default[0] }
    return $roots[0]
}
function Save-DeploymentConfig($cfg) {
    $selectionPath = Join-Path $PSScriptRoot (".install-root-" + $cfg.Environment + ".local.json")
    Save-LocalJson $selectionPath ([pscustomobject]@{InstallRoot=[string]$cfg.InstallRoot})
    $editable = $cfg | Select-Object -Property * -ExcludeProperty InstallRoot,FrontendPublicUrl,DatabaseName
    Save-LocalJson (Join-Path $PSScriptRoot 'deploy.config.json') $editable
}
function Resolve-FrontendOrigin($cfg) {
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
    if ($root -eq $media -or $root.StartsWith($media+'\',[StringComparison]::OrdinalIgnoreCase) -or $media.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Image storage must be outside and separate from the installation root' }
    $otherPrefix = if ($candidate.Environment -eq 'development') { 'ess-ta' } else { 'ess-ta-dev' }
    $other = Get-OtherAttendanceInstallation $candidate
    if ($other) {
        $otherRuntime = Get-Content -LiteralPath (Join-Path $other 'runtime.config.json') -Raw | ConvertFrom-Json
        $otherCaddy = Get-Content -LiteralPath (Join-Path $other 'Caddyfile') -Raw
        $proxy = [regex]::Match($otherCaddy,'(?m)^\s*:(\d+)\s*\{')
        $admin = [regex]::Match($otherCaddy,'(?m)^\s*admin\s+127\.0\.0\.1:(\d+)\s*$')
        if (-not $proxy.Success -or -not $admin.Success -or -not $otherRuntime.FrontendPort -or -not $otherRuntime.BackendPort -or -not $otherRuntime.MediaStoragePath) { throw 'Cannot verify other environment ports and image storage; inspect installed configuration before continuing.' }
        $otherPorts = @([int]$otherRuntime.FrontendPort,[int]$otherRuntime.BackendPort,[int]$proxy.Groups[1].Value,[int]$admin.Groups[1].Value)
        if (@($ports | Where-Object { $_ -in $otherPorts }).Count) { throw 'Production and development ports must not overlap.' }
        $otherMedia = [IO.Path]::GetFullPath([string]$otherRuntime.MediaStoragePath).TrimEnd('\')
        foreach ($p in @($root,$media)) {
          foreach ($q in @($other,$otherMedia)) {
            if ($p -eq $q -or $p.StartsWith($q+'\',[StringComparison]::OrdinalIgnoreCase) -or $q.StartsWith($p+'\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Production and development installation/image directories must be separate.' }
          }
        }
    }
}
function Get-OtherAttendanceInstallation($candidate) {
    $otherEnv = if ($candidate.Environment -eq 'development') { 'production' } else { 'development' }
    $otherCfg = [pscustomobject]@{Environment=$otherEnv}
    $otherPrefix = if ($otherEnv -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    $otherServices = @(Get-Service -Name @("$otherPrefix-backend","$otherPrefix-frontend","$otherPrefix-caddy","$otherPrefix-report-worker") -ErrorAction SilentlyContinue)
    $recorded = @(Get-InstallRoots $otherCfg | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'deployment-state.json') })
    if ($otherServices.Count -or $recorded.Count) { return (Resolve-InstallRoot $otherCfg) }
    return $null
}
function Assert-SeparateAttendanceDatabase($candidate,$secrets) {
    $other = Get-OtherAttendanceInstallation $candidate
    if (-not $other) { return }
    $otherEnvFile = Join-Path $other 'backend\.env'
    if (-not (Test-Path -LiteralPath $otherEnvFile -PathType Leaf)) { throw 'Cannot verify other environment database isolation.' }
    $lines = @(Get-Content -LiteralPath $otherEnvFile | Where-Object { $_ -match '^\s*DB_NAME\s*=' })
    if ($lines.Count -ne 1) { throw 'Cannot verify other environment database name.' }
    $otherName = ($lines[0] -replace '^\s*DB_NAME\s*=\s*','').Trim().Trim('"').Trim("'")
    $name = [string]$secrets.db.name
    # Conservative: distinct schema names even if configured hosts differ (aliases may identify the same server).
    if ($otherName -notmatch '^[A-Za-z0-9_$-]+$' -or $name -notmatch '^[A-Za-z0-9_$-]+$') { throw 'Use simple distinct database schema names for side-by-side deployments.' }
    if ($name -eq $otherName) { throw 'Development and production must use different database names. Shared database deployment refused.' }
    Write-Success 'Separate production/development database names verified'

}
function Select-InstallDrive($cfg, [string]$envName) {
    $roots = @(Get-InstallRoots $cfg)
    $drives = @($roots | ForEach-Object { $_.Substring(0,1).ToUpperInvariant() })
    $oldRoot = [string]$cfg.InstallRoot
    $current = $oldRoot.Substring(0,1).ToUpperInvariant()
    Write-Host "Available installation drives: $($drives -join ', ')"
    $choice = (Read-Host "Install drive [$current] (Q to cancel)").Trim().ToUpperInvariant().TrimEnd('\').TrimEnd(':')
    if ($choice -eq 'Q') { return $false }
    if (-not $choice) { $choice = $current }
    if ($choice -notin $drives) { throw "Invalid or unavailable drive: $choice" }
    $newRoot = @($roots | Where-Object { $_.Substring(0,1) -eq $choice })[0]
    if ($newRoot -ne $oldRoot) {
        $prefix = if ($envName -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
        $services = @(Get-Service -Name @("$prefix-backend","$prefix-frontend","$prefix-caddy","$prefix-report-worker") -ErrorAction SilentlyContinue)
        if ($services.Count -or (Test-Path -LiteralPath (Join-Path $oldRoot 'deployment-state.json'))) { throw 'Existing registered services or recorded deployment detected; drive migration requires manual review.' }
        if (Test-Path -LiteralPath (Join-Path $newRoot 'deployment-state.json')) { throw 'Target contains an existing recorded deployment; inspect before continuing.' }
        if (Test-Path -LiteralPath $oldRoot) { Write-Warning "Incomplete previous directory retained: $oldRoot" }
        if (Test-Path -LiteralPath $newRoot) { Write-Warning "Target directory already exists: $newRoot. Existing files will not be deleted automatically." }
        $cfg.InstallRoot = $newRoot
    }
    Write-Host "Selected install root: $($cfg.InstallRoot)" -ForegroundColor Green
    Write-Host "Image storage (unchanged): $($cfg.MediaStoragePath)"
    return $true
}
function Confirm-DeploymentCredentials([string]$path) {
    $Secrets = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $smtpConfigured = $true
    foreach ($key in @('host','user','pass','from')) {
        if (-not [string]$Secrets.smtp.$key -or [string]$Secrets.smtp.$key -match '^REPLACE_') { $smtpConfigured = $false }
    }
    Write-Host "============================================" -ForegroundColor Cyan
    Write-Host " Deployment Credentials" -ForegroundColor Cyan
    Write-Host "============================================" -ForegroundColor Cyan
    Write-Host " DB configuration : configured" -ForegroundColor Green
    Write-Host (" SMTP             : " + $(if ($smtpConfigured) { "configured" } else { "not configured" })) -ForegroundColor Gray
    Write-Host " Source            : $path" -ForegroundColor Gray
    $resp = Read-Host 'Continue deployment? (Y/n)'
    return ([string]::IsNullOrWhiteSpace($resp) -or $resp -match '^[Yy]$|^yes$')
}
function Edit-DeploymentConfig($cfg, [string]$path, [string]$envName) {
    Write-Host "Configure $envName (Enter keeps current values)" -ForegroundColor Cyan
    foreach ($key in @('FrontendRepo','FrontendBranch','BackendRepo','BackendBranch')) { $cfg.$key = Read-Setting $key ([string]$cfg.$key) -Required }
    $cfg.MediaStoragePath = Read-Setting 'Image storage' ([string]$cfg.MediaStoragePath) -Required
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
    if ($LASTEXITCODE -eq 2) { Write-Host 'Update failed; previous working deployment remains active.' -ForegroundColor Yellow }
    elseif ($LASTEXITCODE -ne 0) { Write-Warning "Operation returned exit code $LASTEXITCODE" }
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

function Invoke-ManualRollback($cfg) {
    if ($NonInteractive -or $DryRun -or $Status -or $Configure -or $ConfigureSecrets) { throw 'Rollback requires an interactive standalone operation.' }
    Assert-ConfigIsolation $cfg
    $statePath = Join-Path $cfg.InstallRoot 'deployment-state.json'
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ' Rollback Complete Deployment' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $statePath)) { Write-Warning 'No successful deployment saved yet.'; return }
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    $versions = @($state.versions)
    if ($versions.Count -lt 2) { Write-Host " Saved deployment: $($state.current.versionName)"; Write-Warning 'A previous successful deployment has not been saved yet.'; return }
    if ($state.current.versionName -ne $versions[-1].versionName) { throw 'Deployment history is inconsistent.' }
    $previous = $versions[-2]
    Write-Host " Current deployment : $($state.current.versionName)" -ForegroundColor Green
    Write-Host " Rollback target    : $($previous.versionName)" -ForegroundColor Yellow
    Write-Host " Backend  : $($state.current.backendCommit) -> $($previous.backendCommit)"
    Write-Host " Frontend : $($state.current.frontendCommit) -> $($previous.frontendCommit)"
    Write-Host ' Restore recorded Git commits; preserve current database, credentials and media.'
    if ((Read-Host 'Continue rollback? (y/N)') -ne 'y') { return }
    Invoke-MenuChild ([string]$cfg.Environment) @('-DriveConfirmed','-ApplyRecordedRollback')
}
function Get-AttendanceServices($cfg) {
    $prefix = if ($cfg.Environment -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    @(
        [pscustomobject]@{Num=1; Component='Frontend'; Name="$prefix-frontend"}
        [pscustomobject]@{Num=2; Component='Backend'; Name="$prefix-backend"}
        [pscustomobject]@{Num=3; Component='Caddy'; Name="$prefix-caddy"}
    )
}
function Set-AttendanceServiceState([string]$name,[string]$action) {
    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $svc) { Write-Host "    Skipping $name (not installed)" -ForegroundColor Gray; Write-DeployLog 'WARN' "$name not installed"; return }
    $target = if ($action -eq 'start') { 'Running' } else { 'Stopped' }
    if ([string]$svc.Status -eq $target) { Write-Success "$name already $target"; return }
    Write-Host "    $action $name ..." -ForegroundColor Yellow
    if ($action -eq 'start') { if ($svc.Status -ne 'StartPending') { $svc.Start() } }
    else { if ($svc.Status -ne 'StopPending') { $svc.Stop() } }
    $svc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]$target,[TimeSpan]::FromSeconds(45))
    $svc.Refresh()
    Write-Success "$name : $($svc.Status)"
}
function Show-ServiceActionMenu($cfg,[string]$action) {
    $components = @(Get-AttendanceServices $cfg)
    Write-Host ''
    Write-Host " A) $action all services"
    foreach ($c in $components) {
        $svc = Get-Service -Name $c.Name -ErrorAction SilentlyContinue
        $label = if ($svc) { [string]$svc.Status } else { 'NOT INSTALLED' }
        $color = if (-not $svc) { 'DarkGray' } elseif ($svc.Status -eq 'Running') { 'Green' } else { 'DarkYellow' }
        Write-Host " $($c.Num)) $($c.Component) [$label]" -ForegroundColor $color
    }
    Write-Host ' B) Back'
    $sub = Read-Host "Select to $action"
    if ($sub -eq 'B') { return }
    if ($sub -eq 'A') {
        $order = if ($action -eq 'start') { @(2,1,3) } else { @(3,1,2) }
        $selected = @(foreach ($n in $order) { $components | Where-Object {$_.Num -eq $n} })
    } else {
        $selected = @($components | Where-Object { [string]$_.Num -eq $sub })
        if (-not $selected.Count) { Write-Warning 'Invalid selection'; return }
    }
    Initialize-DeployLog $cfg
    Write-Step "$action selected services"
    $failed = $false
    foreach ($c in $selected) {
        try { Set-AttendanceServiceState $c.Name $action }
        catch { $failed=$true; Write-Warning $_.Exception.Message; Write-DeployLog 'ERROR' "$($c.Name): $($_.Exception.Message)" }
    }
    if ($failed) { throw 'One or more service operations failed. See deployment log.' }
    Write-DeployLog 'END' "$action operation completed"
}
function Assert-ServiceOwnership($cfg,$registered) {
    if (-not @($registered).Count) { return }
    $root = [IO.Path]::GetFullPath([string]$cfg.InstallRoot).TrimEnd('\')
    $runner = Join-Path $root 'deploy.ps1'
    # MO manages exact environment-scoped service names through Servy.
    # A Servy ImagePath names its wrapper, not the runner. Confirm the
    # wrapper registration against the unique installed deployment record.
    $expected = @(Get-AttendanceServices $cfg | ForEach-Object {$_.Name})
    $prefix = if ($cfg.Environment -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    $expected += "$prefix-report-worker"
    foreach ($svc in $registered) {
        if ($svc.Name -notin $expected) { throw "Unexpected service name: $($svc.Name)" }
        if ($svc.PathName -match [regex]::Escape($runner)) { continue }
        if ($svc.PathName -notmatch '(?i)servy') { throw "Unrecognized service wrapper: $($svc.Name)" }
        $resolved = Resolve-InstallRoot $cfg
        if ($resolved -ne $root) { throw "Service root mismatch: $($svc.Name)" }
        $state = Get-Content -LiteralPath (Join-Path $root 'deployment-state.json') -Raw | ConvertFrom-Json
        if ($state.current.environment -ne $cfg.Environment -or -not (Test-Path -LiteralPath $runner -PathType Leaf)) { throw "Missing deployment ownership evidence: $($svc.Name)" }
    }
}
function Remove-InstallTreeSafely([string]$path) {
    # Detach reparse points without walking their targets. Then use native
    # recursive removal for ordinary directories, not a PowerShell call per file.
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        if ($item.PSIsContainer) { [IO.Directory]::Delete($item.FullName,$false) }
        else { [IO.File]::Delete($item.FullName) }
        return
    }
    if (-not $item.PSIsContainer) { Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop; return }
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($item.FullName)
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
            $attributes = [IO.File]::GetAttributes($entry)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                if ($attributes -band [IO.FileAttributes]::Directory) { [IO.Directory]::Delete($entry,$false) }
                else { [IO.File]::Delete($entry) }
            } elseif ($attributes -band [IO.FileAttributes]::Directory) {
                $pending.Push($entry)
            }
        }
    }
    Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
}
function Uninstall-Deployment($cfg) {
    Assert-ConfigIsolation $cfg
    $root = [IO.Path]::GetFullPath([string]$cfg.InstallRoot).TrimEnd('\')
    if ($root -notin @(Get-InstallRoots $cfg)) { throw 'Unrecognized installation root.' }
    $media = [IO.Path]::GetFullPath([string]$cfg.MediaStoragePath).TrimEnd('\')
    if ($media -eq $root -or $media.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Configured image storage is inside installation root. Move it outside the root and verify it before uninstalling.' }
    $sourceManager = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
    if ($sourceManager -eq $root -or $sourceManager.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Run uninstall from the external deployment repository, not the installed directory.' }
    if (Test-Path -LiteralPath $root) {
        $rootItem = Get-Item -LiteralPath $root -Force
        if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Installation root is a junction or symlink; inspect manually.' }
        $parentItem = Get-Item -LiteralPath (Split-Path $root -Parent) -Force
        if ($parentItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Installation parent is a junction or symlink; inspect manually.' }
        $runtimePath = Join-Path $root 'runtime.config.json'
        if (Test-Path -LiteralPath $runtimePath) {
            $runtime = Get-Content -LiteralPath $runtimePath -Raw | ConvertFrom-Json
            if ($runtime.MediaStoragePath) {
                $installedMedia = [IO.Path]::GetFullPath([string]$runtime.MediaStoragePath).TrimEnd('\')
                if ($installedMedia -eq $root -or $installedMedia.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase)) { throw 'Installed image storage is inside installation root; uninstall refused.' }
            }
        }
        $alias = Get-Item -LiteralPath (Join-Path $root 'uploads') -Force -ErrorAction SilentlyContinue
        if ($alias -and -not ($alias.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            if (-not $alias.PSIsContainer -or @(Get-ChildItem -LiteralPath $alias.FullName -Force).Count) { throw 'Local uploads contains data; reconcile it with persistent image storage before uninstalling.' }
        }
        $legacy = Join-Path $root 'backend\uploads'
        if (Test-Path -LiteralPath $legacy) {
            $legacyItem = Get-Item -LiteralPath $legacy -Force
            if (-not ($legacyItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -and @(Get-ChildItem -LiteralPath $legacy -Force).Count) { throw 'Legacy backend uploads contains data; reconcile it before uninstalling.' }
        }
    }
    $prefix = if ($cfg.Environment -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
    $names = @("$prefix-caddy","$prefix-frontend","$prefix-report-worker","$prefix-backend")
    $registered = @(Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object { $_.Name -in $names })
    Assert-ServiceOwnership $cfg $registered
    if ($registered.Count -and -not (Get-Command servy-cli -ErrorAction SilentlyContinue)) { throw 'Servy CLI is required to uninstall services.' }
    if (-not (Test-Path -LiteralPath $root) -and -not $registered.Count) { Write-Host 'No deployment installed.'; return }
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ' Uninstall Complete Deployment' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ' This will permanently remove:'
    Write-Host '   - Frontend, backend and Caddy services and files'
    Write-Host '   - Source repositories, logs, exports, backups and deployment history'
    Write-Host "   - $root"
    Write-Host ' Persistent attendance-image storage will be preserved:' -ForegroundColor Green
    Write-Host "   $media" -ForegroundColor Green
    Write-Host ' External MySQL and deployment repository credentials will not be deleted.'
    if ((Read-Host 'Type YES to uninstall the complete deployment') -cne 'YES') { Write-Host 'Uninstall cancelled.'; return }
    Initialize-DeployLog $cfg
    foreach ($name in $names) { Set-AttendanceServiceState $name 'stop' }
    foreach ($name in $names) {
        if (Get-Service -Name $name -ErrorAction SilentlyContinue) {
            Invoke-LoggedCommand -File 'servy-cli' -Arguments @('uninstall',"--name=$name",'--quiet') -Label "Unregister $name"
            for ($attempt=0; $attempt -lt 20; $attempt++) {
                if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { break }
                Start-Sleep -Milliseconds 500
            }
            if (Get-Service -Name $name -ErrorAction SilentlyContinue) { throw "Service $name still registered; application files retained." }
            Write-Success "Unregistered $name"
        }
    }
    # Disable the daily writer before deleting logs so it cannot recreate the tree.
    Write-DeployLog 'END' 'Services removed; deleting installation tree.'
    $script:deployLogDir = $null
    $script:deployLog = $null
    if (Test-Path -LiteralPath $root) {
        # Remove the known media alias first, before any recursive cleanup.
        $alias = Get-Item -LiteralPath (Join-Path $root 'uploads') -Force -ErrorAction SilentlyContinue
        if ($alias -and ($alias.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            [IO.Directory]::Delete($alias.FullName,$false)
            Write-Host '    [OK] Detached uploads junction; persistent images untouched.' -ForegroundColor Green
        }
        foreach ($child in @(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop)) {
            Write-Host "    Removing $($child.Name) ..." -ForegroundColor Yellow
            Start-Spinner "Removing $($child.Name)..."
            try { Remove-InstallTreeSafely $child.FullName }
            finally { Stop-Spinner }
            Write-Host "    [OK] Removed $($child.Name)" -ForegroundColor Green
        }
        [IO.Directory]::Delete($root,$false)
    }
    if (Test-Path -LiteralPath $root) { throw "Installation directory still exists: $root" }
    Write-Host '    [OK] Complete deployment uninstalled.' -ForegroundColor Green
    Write-Host "    [OK] Persistent image storage preserved: $media" -ForegroundColor Green
}
function Show-CaddyNetworkConfig($cfg) {
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ' Caddy Reverse Proxy Configuration' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host " Caddy Proxy (user access) : $($cfg.CaddyPort)"
    Write-Host " Caddy Admin API (local only) : $($cfg.CaddyAdminPort)"
    Write-Host " $($cfg.ApiPrefix)/* -> 127.0.0.1:$($cfg.BackendPort)"
    Write-Host " /uploads/* -> 127.0.0.1:$($cfg.BackendPort)"
    Write-Host " /health    -> 127.0.0.1:$($cfg.BackendPort)"
    Write-Host " /*         -> 127.0.0.1:$($cfg.FrontendPort)"
    $file = Join-Path $cfg.InstallRoot 'Caddyfile'
    if (Test-Path -LiteralPath $file) { Write-Host ''; Write-Host ' Installed Caddyfile:'; Get-Content -LiteralPath $file | Out-Host }
    else { Write-Host ' Caddy is not installed yet; routes shown are planned.' }
    Write-Host ' Edit deploy.config.json for port changes, then run Install / Update.'
    Write-Host ' Attendance API, uploads and health routes are required and cannot be removed here.'
}
function Show-DeploymentMenu([string]$initialEnvironment) {
    while ($true) {
        $summary = Get-DeploymentConfig
        $chosen = [string]$summary.Environment
        Clear-Host
        Write-Host '============================================' -ForegroundColor Cyan
        Write-Host ' ESS Attendance Deployment Manager' -ForegroundColor Cyan
        Write-Host '============================================' -ForegroundColor Cyan
        Write-Host " Environment: $chosen"
        Write-Host " Install path: $($summary.InstallRoot)"
        Write-Host " Image storage: $($summary.MediaStoragePath)"
        $state = $null
        $statePath = Join-Path $summary.InstallRoot 'deployment-state.json'
        if (Test-Path -LiteralPath $statePath) {
            try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json; Write-Host " Deployment: $($state.current.versionName)" -ForegroundColor Green } catch { Write-Warning 'Cannot read deployment history' }
        }
        Write-Host ''
        Write-Host '1) Check prerequisites'
        $prefix = if ($chosen -eq 'development') { 'ess-ta-dev' } else { 'ess-ta' }
        $installed = @(Get-Service -Name @("$prefix-backend","$prefix-frontend","$prefix-caddy") -ErrorAction SilentlyContinue).Count -gt 0
        if ($installed) { Write-Host '2) Update complete deployment' } else { Write-Host '2) Install complete deployment' }
        Write-Host '3) Uninstall complete deployment'
        Write-Host '4) Service status / health check'
        Write-Host '5) Start services'
        Write-Host '6) Stop services'
        Write-Host '7) Caddy network config'
        Write-Host '8) Open logs folder'
        if ($state -and @($state.versions).Count -ge 2) {
            Write-Host "9) Rollback deployment ($($state.current.versionName) -> $($state.versions[-2].versionName))"
        } else { Write-Host '9) Rollback deployment [requires two successful versions]' -ForegroundColor DarkGray }
        Write-Host 'Q) Quit'
        $choice = Read-Host 'Select option'
        try {
            switch ($choice) {
                '1' { Initialize-DeployLog $summary; Test-SystemPrerequisites; Show-Preflight $summary $chosen; Write-DeployLog 'END' 'Prerequisite check completed' }
                '2' {
                    $path = Join-Path $PSScriptRoot 'deploy.secrets.json'
                    $currentHash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
                    if ($currentHash -ne $script:confirmedSecretsHash) {
                        Initialize-DeploymentSecrets $path $chosen
                        if (-not (Confirm-DeploymentCredentials $path)) { break }
                        $script:confirmedSecretsHash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
                    }
                    if ((Read-Host 'Install / update complete deployment? (y/N)') -eq 'y') {
                        Invoke-MenuChild $chosen @('-DriveConfirmed')
                    }
                }
                '3' { Uninstall-Deployment $summary }
                '4' { Invoke-MenuChild $chosen @('-Status') }
                '7' { Initialize-DeployLog $summary; Show-CaddyNetworkConfig $summary; Write-DeployLog 'END' 'Caddy configuration viewed' }
                '8' { $dir = Join-Path $summary.InstallRoot 'logs'; if (Test-Path -LiteralPath $dir) { Invoke-Item -LiteralPath $dir } else { Write-Warning 'No logs folder yet.' } }
                '9' { Invoke-MenuChild $chosen @('-Rollback') }
                '5' { Show-ServiceActionMenu $summary 'start' }
                '6' { Show-ServiceActionMenu $summary 'stop' }
                'q' { return }
                default { Write-Warning 'Invalid option' }
            }
        } catch { Write-Warning $_.Exception.Message }
        Read-Host 'Press Enter to continue' | Out-Null
    }
}
$here = $PSScriptRoot
$configPath = Join-Path $here 'deploy.config.json'
$secretsPath = Join-Path $here 'deploy.secrets.json'
$config = Get-DeploymentConfig
$explicitEnvironment = $PSBoundParameters.ContainsKey('Environment')
if ($explicitEnvironment -and $Environment -ne $config.Environment) { throw 'Environment argument does not match deploy.config.json; edit the configuration first' }
$Environment = [string]$config.Environment
if (-not $explicitEnvironment -and -not ($DryRun -or $Status -or $Configure -or $ConfigureSecrets -or $NonInteractive -or $Rollback)) {
    Write-Host "Detected environment from deploy.config.json: $Environment" -ForegroundColor Cyan
    Write-Step 'STEP 1: Confirm installation root'
    if (-not (Select-InstallDrive $config $Environment)) { Write-Host 'Cancelled.'; return }
    Assert-ConfigIsolation $config
    foreach ($path in @($config.InstallRoot,$config.MediaStoragePath)) {
        if (-not (Test-Path -LiteralPath ([IO.Path]::GetPathRoot([string]$path)))) { throw "Configured drive unavailable: $path" }
    }
    Write-Step 'STEP 2: Confirm deployment credentials'
    Initialize-DeploymentSecrets $secretsPath $Environment
    if (-not (Confirm-DeploymentCredentials $secretsPath)) { Write-Host 'Cancelled.'; return }
    $script:confirmedSecretsHash = (Get-FileHash -LiteralPath $secretsPath -Algorithm SHA256).Hash
    Save-DeploymentConfig $config
    Show-DeploymentMenu $Environment
    return
}

if (($DryRun -or $Status) -and ($Configure -or $ConfigureSecrets)) { throw 'Do not combine configuration changes with DryRun or Status' }
if ($NonInteractive -and ($Configure -or $ConfigureSecrets)) { throw 'Configuration requires interactive input' }
if ($Configure) { Edit-DeploymentConfig $config $configPath $Environment; return }
if ($ConfigureSecrets) { Initialize-DeploymentSecrets $secretsPath $Environment -Edit -NoPrompt:$NonInteractive; return }
if ($Rollback) { Invoke-ManualRollback $config; return }
if ($ApplyRecordedRollback -and (-not $explicitEnvironment -or -not $DriveConfirmed -or $DryRun -or $Status -or $Configure -or $ConfigureSecrets)) { throw 'Recorded rollback requires the confirmed rollback menu operation.' }
if (-not ($DryRun -or $Status)) {
    Write-Step 'Checking network access'
    $oldProgress = $ProgressPreference
    try {
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri 'https://github.com' -UseBasicParsing -TimeoutSec 10 | Out-Null
        Write-Success 'Internet: OK'
    } catch {
        Write-Warning 'GitHub network check failed; dependency downloads may fail.'
        if ($NonInteractive -or (Read-Host 'Continue without network verification? (y/N)') -ne 'y') { return }
    } finally { $ProgressPreference = $oldProgress }
    Test-SystemPrerequisites
    if (-not ($NonInteractive -or $DriveConfirmed)) { if (-not (Select-InstallDrive $config $Environment)) { Write-Host 'Cancelled.'; return } }
    Initialize-DeployLog $config
    Assert-ConfigIsolation $config
    foreach ($path in @($config.InstallRoot,$config.MediaStoragePath)) {
        if (-not (Test-Path -LiteralPath ([IO.Path]::GetPathRoot([string]$path)))) { throw "Configured drive unavailable: $path" }
    }
    $frontendOrigin = Resolve-FrontendOrigin $config
    Initialize-DeploymentSecrets $secretsPath $Environment -NoPrompt:($NonInteractive -or $DriveConfirmed)
    if (-not ($NonInteractive -or $DriveConfirmed)) {
        if (-not (Confirm-DeploymentCredentials $secretsPath)) { Write-Host 'Cancelled. No application or service changes made.'; return }
    }
    if (-not $NonInteractive) { Save-DeploymentConfig $config }
    Write-Step 'Preparing complete deployment'
}
$sourceRoot = Join-Path $config.InstallRoot 'source'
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
$staging = Join-Path $installRoot ("staging-" + $stamp + "-" + [guid]::NewGuid().ToString("N"))
$backup = Join-Path $installRoot ("recovery-" + $stamp + "-" + [guid]::NewGuid().ToString("N"))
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
    Invoke-LoggedCommand -File 'robocopy.exe' -Arguments @($source,$destination,'/E','/NFL','/NDL','/NJH','/NJS','/NP','/XJ','/XD','.git','.venv','node_modules','dist','__pycache__','uploads','at_image','exports','/XF','.env','.env.*','*.pyc','*.db','*.sqlite','*.sqlite3','*.db-wal','*.db-shm') -Label "Stage $(Split-Path $destination -Leaf) files" -MaxExit 7
}
function Dotenv-Line([string]$key, [string]$value) {
    if ($value -match "[`r`n]") { throw "$key contains a newline" }
    return "$key=`"$($value.Replace('\','\\').Replace('"','\"'))`""
}
function Write-Utf8([string]$path, [string]$value) {
    [IO.File]::WriteAllText($path, $value, (New-Object System.Text.UTF8Encoding($false)))
}
function Sync-Repository([string]$url, [string]$branch, [string]$destination) {
    if ($DryRun) { Write-Host "Would synchronize $destination from $url ($branch)"; return }
    if (Test-Path $destination) {
        if (-not (Test-Path (Join-Path $destination '.git'))) { throw "Existing source is not a Git checkout: $destination" }
        $currentUrl = (& git -C $destination remote get-url origin).Trim()
        Assert-Exit "Read Git remote"
        if ($currentUrl -ne $url) { throw "Git remote mismatch at $destination" }
        $dirty = & git -C $destination status --porcelain
        Assert-Exit "Check Git status"
        if ($dirty) { throw "Uncommitted changes in $destination; deployment stopped" }
    } else {
        New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
        Invoke-LoggedCommand -File 'git' -Arguments @('clone','--no-checkout','--branch',$branch,'--single-branch',$url,$destination) -Label "Clone source ($branch)" -Component 'git'
        # A no-checkout clone has an empty index; populate it before dirty checks on later runs.
    }
    $ref = "refs/remotes/origin/$branch"
    Invoke-LoggedCommand -File 'git' -Arguments @('-C',$destination,'fetch','--no-tags','origin',("+refs/heads/{0}:{1}" -f $branch,$ref)) -Label "Fetch source ($branch)" -Component 'git'
    $candidate = (& git -C $destination rev-parse --verify "$ref^{commit}").Trim()
    Assert-Exit "Resolve candidate $branch"
    # Managed source checkout only. Installed applications are never reset here.
    Invoke-LoggedCommand -File 'git' -Arguments @('-C',$destination,'checkout','--detach',$candidate) -Label "Select candidate $branch ($candidate)" -Component 'git'
    $actual = (& git -C $destination rev-parse HEAD).Trim()
    Assert-Exit 'Read selected revision'
    if ($actual -ne $candidate) { throw "Candidate checkout mismatch: $branch" }
}
function Select-RecordedCommit([string]$url,[string]$commit,[string]$destination) {
    if ($commit -notmatch '^[a-fA-F0-9]{40}$') { throw 'Invalid recorded Git commit' }
    if (-not (Test-Path -LiteralPath (Join-Path $destination '.git'))) { throw "Managed Git repository missing: $destination" }
    $remote = (& git -C $destination remote get-url origin).Trim()
    Assert-Exit 'Read rollback repository remote'
    if ($remote -ne $url) { throw "Rollback repository remote mismatch: $destination" }
    $dirty = & git -C $destination status --porcelain
    Assert-Exit 'Check rollback repository'
    if ($dirty) { throw "Uncommitted source changes: $destination" }
    & git -C $destination cat-file -e "$commit^{commit}" 2>$null
    if ($LASTEXITCODE -ne 0) {
        Invoke-LoggedCommand -File 'git' -Arguments @('-C',$destination,'fetch','origin',$commit) -Label "Fetch recorded commit $commit" -Component 'git'
    }
    Invoke-LoggedCommand -File 'git' -Arguments @('-C',$destination,'checkout','--detach',$commit) -Label "Select rollback commit $commit" -Component 'git'
    $actual = (& git -C $destination rev-parse HEAD).Trim()
    Assert-Exit 'Verify rollback commit'
    if ($actual -ne $commit) { throw 'Recorded rollback commit mismatch' }
}
function Protect-RecordedCommit([string]$destination,[string]$commit) {
    if ($commit -notmatch '^[a-fA-F0-9]{40}$') { throw 'Invalid deployment commit' }
    Invoke-LoggedCommand -File 'git' -Arguments @('-C',$destination,'update-ref',"refs/ess-deployment/commits/$commit",$commit) -Label "Retain deployment commit $commit" -Component 'git'
}
function Ensure-Service([string]$name, [string]$script, [string]$arguments) {
    if (Get-Service -Name $name -ErrorAction SilentlyContinue) { Write-Success "Service registration retained: $name"; return }
    $powerShell = (Get-Command powershell.exe -ErrorAction Stop).Source
    $parameters = "-NoProfile -ExecutionPolicy Bypass -File `"$script`" $arguments"
    Invoke-LoggedCommand -File 'servy-cli' -Arguments @('install',"--name=$name","--path=$powerShell","--params=$parameters") -Label "Install service $name"
    if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { throw "Service $name was not registered" }
    $script:createdServices += $name
    Write-Success "Service registered: $name"
}
function Initialize-MediaStorage {
    Write-Step "Initialize persistent image storage: $mediaStorage"
    if ($mediaStorage -eq $installRoot -or $mediaStorage.StartsWith($installRoot + '\',[StringComparison]::OrdinalIgnoreCase) -or $installRoot.StartsWith($mediaStorage + '\',[StringComparison]::OrdinalIgnoreCase)) {
        throw 'MediaStoragePath must be outside the installation root'
    }
    New-Item -ItemType Directory -Path $mediaStorage -Force | Out-Null
    $existing = Get-Item -LiteralPath $uploadsAlias -Force -ErrorAction SilentlyContinue
    if ($existing -and ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $target = [string](@($existing.Target)[0])
        if (-not $existing.PSIsContainer -or -not $target -or [IO.Path]::GetFullPath($target).TrimEnd('\') -ne $mediaStorage) { throw 'Unexpected legacy uploads link; inspect manually' }
    } elseif ($existing -and (-not $existing.PSIsContainer -or @(Get-ChildItem -LiteralPath $uploadsAlias -Force).Count)) {
        throw 'Local uploads contains data; reconcile it with persistent storage before deployment'
    }
}
function Remove-LegacyUploadsAlias {
    # Only called after the new direct-storage backend has passed health checks.
    # Keep the old junction intact until then, for automatic rollback.
    $existing = Get-Item -LiteralPath $uploadsAlias -Force -ErrorAction SilentlyContinue
    if (-not $existing) { return }
    if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $target = [string](@($existing.Target)[0])
        if (-not $existing.PSIsContainer -or -not $target -or [IO.Path]::GetFullPath($target).TrimEnd('\') -ne $mediaStorage) { throw 'Unexpected legacy uploads link; inspect manually' }
    } elseif (-not $existing.PSIsContainer -or @(Get-ChildItem -LiteralPath $uploadsAlias -Force).Count) {
        throw 'Local uploads contains data; refusing to delete it'
    }
    [IO.Directory]::Delete($existing.FullName,$false)
    Write-Success 'Removed legacy uploads alias; persistent image storage untouched'
}

function Wait-Health([string]$url) {
    $label = Get-HealthEndpointName $url $config
    Write-Step "Health check: $label ($url)"
    Start-Spinner 'Waiting for health check...'
    try {
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            try {
                $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 2
                if ($response.StatusCode -eq 200) { Stop-Spinner; Write-Success "$label : HTTP 200"; return }
            } catch { }
            Start-Sleep -Seconds 1
        }
        Write-DeployLog 'ERROR' "Health check failed: $url"
        throw "Health check failed: $url"
    } finally { Stop-Spinner }
}

$ports = @([int]$config.FrontendPort, [int]$config.BackendPort, [int]$config.CaddyPort, [int]$config.CaddyAdminPort)
if (@($ports | Where-Object { $_ -lt 1 -or $_ -gt 65535 }).Count -gt 0 -or @($ports | Select-Object -Unique).Count -ne 4) { throw 'FrontendPort, BackendPort, CaddyPort and CaddyAdminPort must be valid and distinct' }
if ($Status) {
    Initialize-DeployLog $config
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ' ESS Attendance Service Status' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    $rows = @(foreach ($c in Get-AttendanceServices $config) {
        $svc = Get-Service -Name $c.Name -ErrorAction SilentlyContinue
        $label = if ($svc) { [string]$svc.Status } else { 'Not installed' }
        Write-DeployLog 'INFO' "$($c.Component) $($c.Name): $label"
        [pscustomobject]@{Component=$c.Component; Service=$c.Name; State=$label}
    })
    $rows | Format-Table -AutoSize | Out-Host
    $statePath = Join-Path $config.InstallRoot 'deployment-state.json'
    if (Test-Path -LiteralPath $statePath) {
        $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        Write-Host " Deployment: $($state.current.versionName)" -ForegroundColor Green
    }
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) { Write-Warning "Legacy worker remains registered: $workerService (retired on successful deployment)" }
    foreach ($url in @("http://127.0.0.1:$($config.FrontendPort)/", "http://127.0.0.1:$($config.BackendPort)/health", "http://127.0.0.1:$($config.CaddyPort)/api/health", "http://127.0.0.1:$($config.CaddyPort)/", "http://127.0.0.1:$($config.CaddyAdminPort)/config/")) {
        $label = Get-HealthEndpointName $url $config
        try {
            $code = (Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5).StatusCode
            Write-Success "$label ($url) : HTTP $code"
        } catch { Write-Warning "$label ($url) : unavailable"; Write-DeployLog 'WARN' "$label ($url) unavailable" }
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
Write-Host "Image storage: $mediaStorage (direct backend access)"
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
$statePath = Join-Path $installRoot 'deployment-state.json'
$priorState = $null
$rollbackTarget = $null
if (Test-Path -LiteralPath $statePath) {
    $priorState = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    if (-not $priorState.current -or -not @($priorState.versions).Count -or $priorState.current.versionName -ne @($priorState.versions)[-1].versionName) { throw 'Invalid deployment history' }
}
if ($ApplyRecordedRollback) {
    if (-not $priorState -or @($priorState.versions).Count -lt 2) { throw 'No previous successful deployment' }
    $rollbackTarget = @($priorState.versions)[-2]
    if ($rollbackTarget.environment -ne $Environment) { throw 'Rollback environment mismatch' }
}
Assert-SeparateAttendanceDatabase $config $secrets
Write-Step "Synchronizing backend repository [$($config.BackendBranch)]"
if ($rollbackTarget) { Select-RecordedCommit ([string]$config.BackendRepo) ([string]$rollbackTarget.backendCommit) $backendSource }
else { Sync-Repository ([string]$config.BackendRepo) ([string]$config.BackendBranch) $backendSource }
$backendCommit = (& git -C $backendSource rev-parse HEAD).Trim()
Assert-Exit 'Read backend revision'
Write-Success "Backend commit: $backendCommit"
Write-Step "Synchronizing frontend repository [$($config.FrontendBranch)]"
if ($rollbackTarget) { Select-RecordedCommit ([string]$config.FrontendRepo) ([string]$rollbackTarget.frontendCommit) $frontendSource }
else { Sync-Repository ([string]$config.FrontendRepo) ([string]$config.FrontendBranch) $frontendSource }
$frontendCommit = (& git -C $frontendSource rev-parse HEAD).Trim()
Assert-Exit 'Read frontend revision'
Write-Success "Frontend commit: $frontendCommit"
Assert-Path (Join-Path $backendSource 'requirements.txt') 'Python requirements'
Assert-Path (Join-Path $frontendSource 'package-lock.json') 'npm lockfile'

 $swapStarted = $false
try {
New-Item -ItemType Directory -Path $installRoot, (Join-Path $installRoot 'caddy'), (Join-Path $installRoot 'exports') -Force | Out-Null
New-Item -ItemType Directory -Path $staging -ErrorAction Stop | Out-Null
$ownedStaging = $true
Write-Step 'Checking existing Caddy executable'
$caddyValid = $false
if (Test-Path -LiteralPath $caddyExe) {
    try {
        $caddyVersion = & $caddyExe version
        $caddyValid = ($LASTEXITCODE -eq 0 -and [bool]$caddyVersion)
        if ($caddyValid) { Write-Success "Existing Caddy: $caddyVersion" }
    } catch { $caddyValid = $false }
}
if (-not $caddyValid) {
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Automatic Caddy download requires 64-bit Windows' }
    $arch = switch ((Get-CimInstance Win32_Processor | Select-Object -First 1).Architecture) {
        9 { 'amd64' }
        12 { 'arm64' }
        default { throw 'Unsupported Windows CPU architecture for automatic Caddy installation' }
    }
    if (Test-Path -LiteralPath $caddyExe) { Write-Warning 'Existing Caddy executable is invalid; a verified replacement will be downloaded.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $oldProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        Write-Step 'Resolving official Caddy release'
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/caddyserver/caddy/releases/latest' -UseBasicParsing -TimeoutSec 30
        $version = ([string]$release.tag_name).TrimStart('v')
        if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Unable to resolve stable Caddy release' }
        $archive = ('caddy_{0}_windows_{1}.zip' -f $version,$arch)
        $releaseUrl = "https://github.com/caddyserver/caddy/releases/download/v$version"
        $checksumsUrl = "$releaseUrl/" + ('caddy_{0}_checksums.txt' -f $version)
        $downloaded = $false
        for ($attempt=1; $attempt -le 3; $attempt++) {
            $temp = Join-Path (Split-Path $caddyExe -Parent) ("download-" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $temp -ErrorAction Stop | Out-Null
            try {
                Write-Step "Downloading Caddy v$version ($arch), attempt $attempt/3"
                $zip = Join-Path $temp $archive
                $checksums = Join-Path $temp 'checksums.txt'
                Start-Spinner 'Downloading verified Caddy release...'
                try {
                    Invoke-WebRequest -Uri $checksumsUrl -OutFile $checksums -UseBasicParsing -TimeoutSec 60
                    Invoke-WebRequest -Uri "$releaseUrl/$archive" -OutFile $zip -UseBasicParsing -TimeoutSec 300
                } finally { Stop-Spinner }
                $pattern = '(?m)^\s*([a-fA-F0-9]{128}|[a-fA-F0-9]{64})\s+\*?' + [regex]::Escape($archive) + '\s*$'
                $match = [regex]::Match((Get-Content -LiteralPath $checksums -Raw),$pattern)
                if (-not $match.Success) { throw 'Release checksum missing for Windows archive' }
                $expected = $match.Groups[1].Value
                $algorithm = if ($expected.Length -eq 128) { 'SHA512' } else { 'SHA256' }
                if ((Get-FileHash -LiteralPath $zip -Algorithm $algorithm).Hash -ne $expected) { throw 'Caddy archive checksum mismatch' }
                Write-Success "Caddy archive $algorithm verified"
                $extract = Join-Path $temp 'extracted'
                Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force
                $candidate = Get-ChildItem -LiteralPath $extract -Filter 'caddy.exe' -File -Recurse | Select-Object -First 1
                if (-not $candidate) { throw 'Caddy executable missing in official archive' }
                $candidateVersion = & $candidate.FullName version
                if ($LASTEXITCODE -ne 0 -or -not $candidateVersion) { throw 'Downloaded Caddy cannot execute' }
                if (Test-Path -LiteralPath $caddyExe) {
                    $invalidCopy = "$caddyExe.invalid-$([guid]::NewGuid().ToString('N'))"
                    Move-Item -LiteralPath $caddyExe -Destination $invalidCopy -ErrorAction Stop
                    try { Move-Item -LiteralPath $candidate.FullName -Destination $caddyExe -ErrorAction Stop }
                    catch { Move-Item -LiteralPath $invalidCopy -Destination $caddyExe -ErrorAction Stop; throw }
                } else { Move-Item -LiteralPath $candidate.FullName -Destination $caddyExe -ErrorAction Stop }
                Write-Success "Caddy installed: $candidateVersion"
                $downloaded = $true
                break
            } catch {
                Write-Warning "Caddy download attempt $attempt failed: $($_.Exception.Message)"
                Write-DeployLog 'ERROR' "Caddy download attempt $attempt failed: $($_.Exception.Message)"
                if ($attempt -eq 3) { throw }
                Start-Sleep -Seconds (2 * $attempt)
            } finally {
                Stop-Spinner
                Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not $downloaded) { throw 'Unable to install verified Caddy release' }
    } finally { $ProgressPreference = $oldProgress }
}
Invoke-LoggedCommand -File $caddyExe -Arguments @('version') -Label 'Validate Caddy executable' -Component 'caddy'
New-Item -ItemType Directory -Path $backendStage,$frontendStage -Force | Out-Null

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
    (Dotenv-Line 'MEDIA_STORAGE_PATH' $mediaStorage),
    (Dotenv-Line 'REPORT_EXPORT_ROOT' (Join-Path $installRoot 'exports'))
)
$desiredEnv = $envLines -join [char]10
$desiredFrontendEnv = "VITE_API_BASE_URL=same-origin" + [char]10
if ($rollbackTarget) {
    # Rebuild previous application code using current operational settings.
    # Never reintroduce archived passwords, JWT keys or image paths.
    Assert-Path $installedEnv 'Current backend environment'
    $desiredEnv = Get-Content -LiteralPath $installedEnv -Raw
}
$backendChanged = (-not $priorState -or $priorState.current.backendCommit -ne $backendCommit -or -not (Test-Path -LiteralPath (Join-Path $backend '.venv\Scripts\python.exe')) -or -not (Test-Path -LiteralPath $installedEnv) -or (Get-Content -LiteralPath $installedEnv -Raw) -cne $desiredEnv)
$frontEnv = Join-Path $frontend '.env.production'
$frontendChanged = (-not $priorState -or $priorState.current.frontendCommit -ne $frontendCommit -or -not (Test-Path -LiteralPath (Join-Path $frontend 'dist\index.html')) -or -not (Test-Path -LiteralPath (Join-Path $frontend 'serve-frontend.cjs')) -or -not (Test-Path -LiteralPath $frontEnv) -or (Get-Content -LiteralPath $frontEnv -Raw) -cne $desiredFrontendEnv)
Write-Step 'Checking component changes'
if ($backendChanged) { Write-Host '    Backend: update required' -ForegroundColor Yellow; Copy-Source $backendSource $backendStage; Write-Utf8 (Join-Path $backendStage '.env') $desiredEnv }
else { Write-Success "Backend already current: $backendCommit" }
if ($frontendChanged) { Write-Host '    Frontend: update required' -ForegroundColor Yellow; Copy-Source $frontendSource $frontendStage; Write-Utf8 (Join-Path $frontendStage '.env.production') $desiredFrontendEnv }
else { Write-Success "Frontend already current: $frontendCommit" }

if ($backendChanged) {
Write-Step 'Backend: creating Python environment and installing dependencies'
Push-Location $backendStage
try {
    Invoke-LoggedCommand -File $pythonExe -Arguments @('-m','venv','.venv') -Label 'Create Python environment' -Component 'backend'
    Invoke-LoggedCommand -File (Join-Path $backendStage '.venv\Scripts\python.exe') -Arguments @('-m','pip','install','--disable-pip-version-check','--progress-bar','off','-r','requirements.txt') -Label 'Install backend dependencies' -Component 'backend'
    $mediaCheck = "from app.core.config import settings; assert settings.DB_DRIVER == 'mysql'; from app.services.image_storage import ImageStorageService; from pathlib import Path; import os; expected=Path(os.environ['ESS_EXPECTED_MEDIA']).resolve(); root=ImageStorageService.UPLOAD_ROOT; assert hasattr(settings,'MEDIA_STORAGE_PATH') and settings.MEDIA_STORAGE_PATH and root.resolve() == expected and settings.media_storage_path == expected, 'Backend does not support configured direct image storage'"
    $priorExpectedMedia = [Environment]::GetEnvironmentVariable('ESS_EXPECTED_MEDIA','Process')
    $env:ESS_EXPECTED_MEDIA = $mediaStorage
    try {
        Invoke-LoggedCommand -File (Join-Path $backendStage '.venv\Scripts\python.exe') -Arguments @('-c',$mediaCheck) -Label 'Validate backend MySQL and configured media storage' -Component 'backend' -Sensitive
    } finally { [Environment]::SetEnvironmentVariable('ESS_EXPECTED_MEDIA',$priorExpectedMedia,'Process') }
    Invoke-LoggedCommand -File (Join-Path $backendStage '.venv\Scripts\python.exe') -Arguments @('-c',"from sqlalchemy import text; from app.core.database import engine; connection=engine.connect(); print(connection.execute(text('SELECT 1')).scalar()); connection.close()") -Label 'Connect to MySQL service' -Component 'backend' -Sensitive
} finally { Pop-Location }
Write-Success 'Backend configuration and MySQL connection verified'
}
if ($frontendChanged) {
Write-Step 'Frontend: installing npm dependencies and building'
Push-Location $frontendStage
try {
    Invoke-LoggedCommand -File $npmExe -Arguments @('ci','--no-progress') -Label 'Install frontend dependencies' -Component 'frontend'
    $previousApiBase = [Environment]::GetEnvironmentVariable('VITE_API_BASE_URL', 'Process')
    $env:VITE_API_BASE_URL = 'same-origin'
    try { Invoke-LoggedCommand -File $npmExe -Arguments @('run','build') -Label 'Build frontend' -Component 'frontend' }
    finally {
        if ($null -eq $previousApiBase) { Remove-Item Env:VITE_API_BASE_URL -ErrorAction SilentlyContinue }
        else { $env:VITE_API_BASE_URL = $previousApiBase }
    }
} finally { Pop-Location }

Write-Success 'Frontend build completed'
Write-Step 'Generating frontend runtime and Caddy routing'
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
}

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
Invoke-LoggedCommand -File $caddyExe -Arguments @('validate','--config',$candidateCaddy,'--adapter','caddyfile') -Label 'Validate Caddy configuration' -Component 'caddy'

$installedScript = Join-Path $installRoot 'deploy.ps1'
$runtimeConfig = [ordered]@{ FrontendPort = [int]$config.FrontendPort; BackendPort = [int]$config.BackendPort; NodeExe = $nodeExe; FrontendOrigin = $frontendOrigin; MediaStoragePath = $mediaStorage }
$runtimePath = Join-Path $installRoot 'runtime.config.json'
$runnerChanged = (-not (Test-Path -LiteralPath $installedScript) -or (Get-FileHash -LiteralPath $installedScript).Hash -ne (Get-FileHash -LiteralPath $PSCommandPath).Hash)
$runtimeChanged = $true
if (Test-Path -LiteralPath $runtimePath) {
    $oldRuntime = Get-Content -LiteralPath $runtimePath -Raw | ConvertFrom-Json
    $runtimeChanged = $false
    foreach ($key in $runtimeConfig.Keys) { if ([string]$oldRuntime.$key -cne [string]$runtimeConfig[$key]) { $runtimeChanged=$true } }
}
$caddyChanged = (-not (Test-Path -LiteralPath $caddyfile) -or (Get-Content -LiteralPath $caddyfile -Raw) -cne $newCaddy)
$allServices = @($caddyService,$frontendService,$backendService)
$services = @()
if ($runnerChanged -or $runtimeChanged) { $services = $allServices }
else {
    if ($caddyChanged -or -not (Get-Service -Name $caddyService -ErrorAction SilentlyContinue)) { $services += $caddyService }
    if ($frontendChanged -or -not (Get-Service -Name $frontendService -ErrorAction SilentlyContinue)) { $services += $frontendService }
    if ($backendChanged -or -not (Get-Service -Name $backendService -ErrorAction SilentlyContinue)) { $services += $backendService }
}
if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) { $services += $workerService }
$runnerNames = @()
if ($runnerChanged) { $runnerNames += 'deploy.ps1' }
if ($runtimeChanged) { $runnerNames += 'runtime.config.json' }
$changedItems = @($runnerNames)
if ($backendChanged) { $changedItems += 'backend' }
if ($frontendChanged) { $changedItems += 'frontend' }
if ($caddyChanged) { $changedItems += 'Caddyfile' }
$healthUrls = @("http://127.0.0.1:$($config.BackendPort)/health","http://127.0.0.1:$($config.FrontendPort)/","http://127.0.0.1:$($config.CaddyPort)$($config.ApiPrefix)/health","http://127.0.0.1:$($config.CaddyPort)/","http://127.0.0.1:$($config.CaddyAdminPort)/config/")
if (-not $changedItems.Count -and -not $services.Count -and -not $rollbackTarget -and -not (Get-Item -LiteralPath $uploadsAlias -Force -ErrorAction SilentlyContinue)) {
    foreach ($name in @($backendService,$frontendService,$caddyService)) { Set-AttendanceServiceState $name 'start' }
    foreach ($url in $healthUrls) { Wait-Health $url }
    Write-Success "Everything is already current: $($priorState.current.versionName). No new deployment version created."
    Write-DeployLog 'END' 'No component or configuration changes.'
    return
}
Write-Host " Components/files changing: $($changedItems -join ', ')"
Write-Host " Services affected: $($services -join ', ')"
$runningBefore = @(@($allServices) + @($workerService) | Where-Object { (Get-Service -Name $_ -ErrorAction SilentlyContinue).Status -eq 'Running' })
$createdServices = @()
$swapStarted = $false
$recoveryVerified = $false
$stateCommitted = $false
try {
    New-Item -ItemType Directory -Path $backup -ErrorAction Stop | Out-Null
    if ($caddyChanged -and (Test-Path $caddyfile)) { $oldCaddyfile = Get-Content $caddyfile -Raw; Copy-Item -LiteralPath $caddyfile -Destination (Join-Path $backup 'Caddyfile') }
    foreach ($runner in $runnerNames) {
        $runnerPath = Join-Path $installRoot $runner
        if (Test-Path $runnerPath) { Copy-Item $runnerPath (Join-Path $backup $runner) }
    }
    Write-Step 'Stopping services and activating candidate (automatic rollback enabled)'
    $swapStarted = $true
    foreach ($name in $services) {
        Set-AttendanceServiceState $name 'stop'
    }
    $legacyUploads = Join-Path $backend 'uploads'
    if ((Test-Path $legacyUploads) -and @(Get-ChildItem -LiteralPath $legacyUploads -Force).Count -gt 0) { throw 'Legacy backend/uploads contains files; reconcile them into persistent storage before deployment' }
    Initialize-MediaStorage
    $probe = Join-Path $mediaStorage (".deployment-probe-" + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($probe,'media storage verification')
        if (-not (Test-Path -LiteralPath $probe -PathType Leaf)) { throw 'Direct media storage write verification failed' }
    } finally {
        if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Force -ErrorAction Stop }
    }
    Write-Success "Physical image storage writable: $mediaStorage"
    if ($frontendChanged) {
        if (Test-Path $frontend) { Move-Item $frontend (Join-Path $backup 'frontend') }
        Move-Item $frontendStage $frontend; $frontendMoved = $true
    }
    if ($backendChanged) {
    if (Test-Path $backend) { Move-Item $backend (Join-Path $backup 'backend') }
    Move-Item $backendStage $backend; $backendMoved = $true
    Write-Step 'Preparing final backend environment'
    Remove-Item (Join-Path $backend '.venv') -Recurse -Force
    Push-Location $backend
    try {
        Invoke-LoggedCommand -File $pythonExe -Arguments @('-m','venv','.venv') -Label 'Create final Python environment' -Component 'backend'
        Invoke-LoggedCommand -File (Join-Path $backend '.venv\Scripts\python.exe') -Arguments @('-m','pip','install','--disable-pip-version-check','--progress-bar','off','-r','requirements.txt') -Label 'Install final backend dependencies' -Component 'backend'
    } finally { Pop-Location }
    }
    if ($caddyChanged) { Write-Utf8 $caddyfile $newCaddy }
    if ($runnerChanged) { Copy-Item -LiteralPath $PSCommandPath -Destination $installedScript -Force }
    if ($runtimeChanged) { Write-Utf8 $runtimePath ($runtimeConfig | ConvertTo-Json) }
    Write-Step 'Registering Windows services'
    Ensure-Service $frontendService $installedScript '-Mode Frontend'
    Ensure-Service $backendService $installedScript '-Mode Backend'
    Ensure-Service $caddyService $installedScript '-Mode Caddy'
    Write-Step 'Starting backend, frontend and Caddy'
    Set-AttendanceServiceState $backendService 'start'
    Wait-Health $healthUrls[0]
    Set-AttendanceServiceState $frontendService 'start'
    Wait-Health $healthUrls[1]
    Set-AttendanceServiceState $caddyService 'start'
    foreach ($url in $healthUrls[2..4]) { Wait-Health $url }
    # Retire the obsolete worker only after the replacement deployment is healthy.
    # Keep its files, database and exports. Before this point rollback can restore the prior service.
    if (Get-Service -Name $workerService -ErrorAction SilentlyContinue) {
        try {
            & sc.exe delete $workerService | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-Warning "Retired worker is stopped but could not be unregistered: $workerService" }
            else { Write-Host "Retired worker unregistered: $workerService" -ForegroundColor Green }
        } catch { Write-Warning "Could not unregister retired worker: $workerService" }
    }
    # Verify the active backend uses the explicit physical path, even when its code was unchanged.
    $oldExpectedMedia = [Environment]::GetEnvironmentVariable('ESS_EXPECTED_MEDIA','Process')
    $env:ESS_EXPECTED_MEDIA = $mediaStorage
    Push-Location $backend
    try {
        $directCheck = "from pathlib import Path; import os; from app.core.config import settings; from app.services.image_storage import ImageStorageService; from app.main import UPLOAD_DIR; expected=Path(os.environ['ESS_EXPECTED_MEDIA']).resolve(); assert settings.MEDIA_STORAGE_PATH and settings.media_storage_path == expected and ImageStorageService.UPLOAD_ROOT.resolve() == expected and UPLOAD_DIR.resolve() == expected"
        Invoke-LoggedCommand -File (Join-Path $backend '.venv\Scripts\python.exe') -Arguments @('-c',$directCheck) -Label 'Verify active direct image storage' -Component 'backend' -Sensitive
    } finally { Pop-Location; [Environment]::SetEnvironmentVariable('ESS_EXPECTED_MEDIA',$oldExpectedMedia,'Process') }
    # MO-style version state: only current + previous successful revisions.
    # Keep an increasing counter even when manually switching back to an older label.
    $history = @()
    $highest = 0
    if ($priorState) {
        $history = @($priorState.versions)
        $highest = [int]$priorState.highestVersion
        foreach ($entry in $history) {
            if ([string]$entry.versionName -match '^v(\d+)$') { $highest = [Math]::Max($highest,[int]$Matches[1]) }
        }
    }
    if ($rollbackTarget -or $changedItems.Count) {
        Protect-RecordedCommit $backendSource $backendCommit
        Protect-RecordedCommit $frontendSource $frontendCommit
        if ($priorState) {
            Protect-RecordedCommit $backendSource ([string]$priorState.current.backendCommit)
            Protect-RecordedCommit $frontendSource ([string]$priorState.current.frontendCommit)
        }
        if ($rollbackTarget) { $version = [string]$rollbackTarget.versionName }
        else { $highest++; $version = "v$highest" }
        $record = [pscustomobject]@{ versionName=$version; deployedAt=(Get-Date).ToString('o'); backendCommit=$backendCommit; frontendCommit=$frontendCommit; environment=$Environment }
        $newHistory = @()
        if ($priorState) {
            $old = $priorState.current
            $newHistory += [pscustomobject]@{versionName=$old.versionName;deployedAt=$old.deployedAt;backendCommit=$old.backendCommit;frontendCommit=$old.frontendCommit;environment=$old.environment}
        }
        $newHistory += $record
        Save-LocalJson $statePath ([pscustomobject]@{ current=$record; versions=$newHistory; highestVersion=$highest })
        $stateCommitted = $true
        if ($rollbackTarget) { Write-Success "Rollback complete. Current: $version" }
        else { Write-Success "Deployment promoted: $version" }
    } else { Write-Success "Services repaired; deployment remains $($priorState.current.versionName)" }
    $recoveryVerified = $true
    try { Remove-LegacyUploadsAlias } catch { Write-Warning "Legacy uploads alias could not be removed: $($_.Exception.Message)" }
    Write-Success "Deployment healthy at $frontendOrigin"
    Write-DeployLog 'END' 'Deployment completed successfully.'
} catch {
    $failure = $_
    Write-DeployLog 'ERROR' 'Deployment failed; see console for details.'
    Write-Warning "Deployment failed: $($failure.Exception.Message)"
    if ($stateCommitted) { Write-Warning 'Deployment state already committed; retaining recovery files for manual inspection.'; throw $failure }
    if (-not $swapStarted) { $recoveryVerified = $true; throw $failure }
    Write-Step 'Restoring previous application and service state'
    foreach ($name in $services) {
        Set-AttendanceServiceState $name 'stop'
    }
    if ($backendMoved) { Remove-InstallTreeSafely $backend }
    if ($frontendMoved) { Remove-InstallTreeSafely $frontend }
    if (Test-Path (Join-Path $backup 'backend')) { Move-Item (Join-Path $backup 'backend') $backend }
    if (Test-Path (Join-Path $backup 'frontend')) { Move-Item (Join-Path $backup 'frontend') $frontend }
    if ($caddyChanged) {
        if ($null -ne $oldCaddyfile) { Write-Utf8 $caddyfile $oldCaddyfile }
        elseif (Test-Path $caddyfile) { Remove-Item $caddyfile -Force }
    }
    foreach ($runner in $runnerNames) {
        $saved = Join-Path $backup $runner
        $target = Join-Path $installRoot $runner
        if (Test-Path $saved) { Copy-Item $saved $target -Force }
        elseif (Test-Path $target) { Remove-Item $target -Force }
    }
    foreach ($name in $createdServices) {
        Invoke-LoggedCommand -File 'servy-cli' -Arguments @('uninstall',"--name=$name",'--quiet') -Label "Remove failed candidate service $name"
    }
    foreach ($name in @($backendService,$workerService,$frontendService,$caddyService)) {
        if ($runningBefore -contains $name) { Set-AttendanceServiceState $name 'start' }
    }
    if ($priorState) {
        if (@(@($backendService,$frontendService,$caddyService) | Where-Object { (Get-Service -Name $_ -ErrorAction SilentlyContinue).Status -ne 'Running' }).Count -eq 0) {
            foreach ($url in $healthUrls) { Wait-Health $url }
            $recoveryVerified = $true
            Write-Success "Automatic rollback verified. Deployment remains $($priorState.current.versionName)."
            $script:reportedDeploymentFailure = $true
            $script:verifiedRollbackFailure = $true
        } else { Write-Warning "Previous files restored; prior service state was not fully running. Health not confirmed." }
    } else { Write-Warning 'First installation failed; no prior successful version exists.'; $recoveryVerified = $true }
    throw $failure
} finally {
    if ($recoveryVerified -and (Test-Path -LiteralPath $backup)) {
        try { Remove-InstallTreeSafely $backup; Write-Host '    [OK] Temporary recovery files removed.' -ForegroundColor Green }
        catch { Write-Warning "Temporary recovery cleanup failed: $backup" }
    } elseif (Test-Path -LiteralPath $backup) { Write-Warning "Recovery files retained because recovery was not verified: $backup" }
}
} catch {
    if (-not $swapStarted) {
        $candidateFailure = $_.Exception.Message
        $label = if ($candidateFailure -match 'Build frontend failed') { 'Frontend candidate build failed.' } else { "Candidate preparation failed: $candidateFailure" }
        Write-Host "[ERROR] $label" -ForegroundColor Red
        Write-Host '[WARNING] No live component was changed; no rollback is required.' -ForegroundColor Yellow
        Write-DeployLog 'ERROR' $candidateFailure
        Write-DeployLog 'WARN' 'No live component was changed; no rollback is required.'
        $script:reportedDeploymentFailure = $true
        $script:candidateRejected = $true
    }
    throw
} finally {
    if ($ownedStaging -and (Test-Path -LiteralPath $staging)) {
        try {
            Remove-InstallTreeSafely $staging
            Write-Host '    [OK] Temporary staging files removed.' -ForegroundColor Green
        } catch { Write-Warning "Staging cleanup failed: $staging" }
    }
    if ($script:candidateRejected) {
        if ($priorState) { Write-Host "    [OK] Current deployment remains $($priorState.current.versionName)." -ForegroundColor Green }
        else { Write-Host '    No successful deployment exists yet.' -ForegroundColor Yellow }
    }
}
