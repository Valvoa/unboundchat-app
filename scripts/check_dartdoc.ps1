# SPDX-License-Identifier: MIT
# Dartdoc coverage gate — compatibility wrapper.
# Usage: .\scripts\check_dartdoc.ps1 [-Detail]
#
# The cross-platform implementation lives in tool/check_dartdoc.dart. Keep
# this wrapper for existing Windows entry points and propagate its exit code.

param(
    [switch]$Detail
)

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path "$PSScriptRoot\..").Path
Set-Location $ProjectRoot

$dartCommand = Get-Command dart -ErrorAction SilentlyContinue
if (-not $dartCommand) {
    Write-Host ""
    Write-Host "  dart is required for the dartdoc gate but was not found." -ForegroundColor Red
    Write-Host ""
    exit 1
}

$gateArgs = @('run', 'tool/check_dartdoc.dart')
if ($Detail) { $gateArgs += '--detail' }

& dart @gateArgs
exit $LASTEXITCODE
