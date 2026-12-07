#Requires -Version 5.1
#Requires -RunAsAdministrator
param([switch]$DryRun, [switch]$Status, [switch]$Apply, [switch]$Rollback, [switch]$TestSQLite, [ValidatePattern('^[A-Za-z]
$ErrorActionPreference = 'Stop'
$driveArgs = @{}
if ($Drive) { $driveArgs.Drive = $Drive }
& (Join-Path $PSScriptRoot 'deploy.ps1') -Environment development -DryRun:$DryRun -Status:$Status -Apply:$Apply -Rollback:$Rollback -TestSQLite:$TestSQLite
)][string]$Drive)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'deploy.ps1') -Environment development -DryRun:$DryRun -Status:$Status -Apply:$Apply -Rollback:$Rollback -TestSQLite:$TestSQLite @driveArgs
