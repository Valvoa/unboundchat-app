# SPDX-License-Identifier: MIT
# Build All Platforms and Archive
# Usage: .\scripts\build_all.ps1 [-Windows] [-Android] [-iOS]
# Default: builds all available platforms

param(
    [switch]$Windows,
    [switch]$Android,
    [switch]$iOS
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot

Set-Location $ProjectRoot

# Default to all if no flags specified
if (-not $Windows -and -not $Android -and -not $iOS) {
    $Windows = $true
    $Android = $true
    # $iOS = $true  # Uncomment when iOS is set up
}

# Get version from pubspec.yaml
$pubspec = Get-Content "$ProjectRoot\pubspec.yaml" -Raw
if ($pubspec -match 'version:\s*(\d+\.\d+\.\d+)') {
    $Version = $Matches[1]
} else {
    $Version = "0.0.0"
}

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Building UnboundChat v$Version" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

$Success = @()
$Failed = @()
$OverallExitCode = 0

# Build Windows
if ($Windows) {
    Write-Host "--- Windows Build ---" -ForegroundColor Magenta
    try {
        $LASTEXITCODE = 0
        & "$ProjectRoot\scripts\build_windows.ps1"
        $WindowsExitCode = $LASTEXITCODE
        if ($WindowsExitCode -ne 0) {
            Write-Host "Windows build failed with exit code $WindowsExitCode." -ForegroundColor Red
            $Failed += "Windows"
            if ($OverallExitCode -eq 0) {
                $OverallExitCode = $WindowsExitCode
            }
        } else {
            $Success += "Windows"
        }
    } catch {
        Write-Host "Windows build failed: $_" -ForegroundColor Red
        $Failed += "Windows"
        if ($OverallExitCode -eq 0) {
            $OverallExitCode = 1
        }
    }
    Write-Host ""
}

# Build Android
if ($Android) {
    Write-Host "--- Android Build ---" -ForegroundColor Magenta
    try {
        $LASTEXITCODE = 0
        & "$ProjectRoot\scripts\build_android.ps1" -All
        $AndroidExitCode = $LASTEXITCODE
        if ($AndroidExitCode -ne 0) {
            Write-Host "Android build failed with exit code $AndroidExitCode." -ForegroundColor Red
            $Failed += "Android"
            if ($OverallExitCode -eq 0) {
                $OverallExitCode = $AndroidExitCode
            }
        } else {
            $Success += "Android"
        }
    } catch {
        Write-Host "Android build failed: $_" -ForegroundColor Red
        $Failed += "Android"
        if ($OverallExitCode -eq 0) {
            $OverallExitCode = 1
        }
    }
    Write-Host ""
}

# Build iOS (placeholder)
if ($iOS) {
    Write-Host "--- iOS Build ---" -ForegroundColor Magenta
    Write-Host "iOS build not yet implemented (requires macOS)" -ForegroundColor Yellow
    Write-Host ""
}

# Summary
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Build Summary" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

if ($Success.Count -gt 0) {
    Write-Host "Succeeded: $($Success -join ', ')" -ForegroundColor Green
}

if ($Failed.Count -gt 0) {
    Write-Host "Failed: $($Failed -join ', ')" -ForegroundColor Red
}

Write-Host ""
Write-Host "Releases saved to: $ProjectRoot\releases\v$Version\" -ForegroundColor White

exit $OverallExitCode
