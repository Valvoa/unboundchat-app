# SPDX-License-Identifier: MIT
# Vendored package quality gate — compatibility wrapper.
# Usage: .\scripts\check_vendored_packages.ps1
#
# The cross-platform implementation lives in
# tool/check_vendored_packages.dart. Keep this wrapper for existing Windows
# entry points and propagate the Dart process exit code unchanged.

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path "$PSScriptRoot\..").Path
Set-Location $ProjectRoot

$dartCommand = Get-Command dart -ErrorAction SilentlyContinue
if (-not $dartCommand) {
    Write-Host ""
    Write-Host "  dart is required for the vendored package gate but was not found." -ForegroundColor Red
    Write-Host ""
    exit 1
}

& dart run tool/check_vendored_packages.dart
exit $LASTEXITCODE
