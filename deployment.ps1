#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun, [switch]$Status, [switch]$Apply, [switch]$Rollback, [switch]$TestSQLite, [ValidatePattern('^[A-Za-z]$')][string]$Drive)
$ErrorActionPreference = 'Stop'
$argsForInstaller = @{Environment='development';DryRun=$DryRun;Status=$Status;Apply=$Apply;Rollback=$Rollback;TestSQLite=$TestSQLite}
if ($Drive) { $argsForInstaller.Drive = $Drive }
& (Join-Path $PSScriptRoot 'deploy.ps1') @argsForInstaller
