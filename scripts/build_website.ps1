# SPDX-License-Identifier: MIT
# Build Website for Manual Deployment
# Usage: .\scripts\build_website.ps1
# Output: website/out/ plus Worker bundle ready for `bun run deploy`

param(
    [switch]$Open  # Open the output folder after build
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$WebsiteDir = Join-Path $ProjectRoot "website"
$OutDir = Join-Path $WebsiteDir "out"

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  UnboundChat Website Builder" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# Check if website directory exists
if (-not (Test-Path $WebsiteDir)) {
    Write-Host "ERROR: Website directory not found at $WebsiteDir" -ForegroundColor Red
    exit 1
}

# Navigate to website directory
Push-Location $WebsiteDir

try {
    if ([string]::IsNullOrWhiteSpace($env:NEXT_PUBLIC_TURNSTILE_SITE_KEY)) {
        throw "NEXT_PUBLIC_TURNSTILE_SITE_KEY is required for a deployable support form"
    }

    $RequiredBunVersion = "1.3.14"
    $BunCommand = Get-Command bun -ErrorAction SilentlyContinue
    if (-not $BunCommand) {
        throw "Bun $RequiredBunVersion is required but was not found"
    }
    $BunVersion = (& bun --version).Trim()
    if ($LASTEXITCODE -ne 0 -or $BunVersion -ne $RequiredBunVersion) {
        throw "Bun $RequiredBunVersion is required; found '$BunVersion'"
    }

    Write-Host "[1/3] Installing frozen dependencies..." -ForegroundColor Yellow
    bun install --frozen-lockfile
    if ($LASTEXITCODE -ne 0) { throw "bun install --frozen-lockfile failed" }

    # Clean previous build
    if (Test-Path $OutDir) {
        Write-Host "[2/3] Cleaning previous build..." -ForegroundColor Yellow
        Remove-Item -Recurse -Force $OutDir
    } else {
        Write-Host "[2/3] No previous build to clean" -ForegroundColor Green
    }

    # Build the site
    Write-Host "[3/3] Building website..." -ForegroundColor Yellow
    bun run build
    if ($LASTEXITCODE -ne 0) { throw "Build failed" }

    Write-Host ""
    Write-Host "========================================" -ForegroundColor Green
    Write-Host "  Build Complete!" -ForegroundColor Green
    Write-Host "========================================" -ForegroundColor Green
    Write-Host ""
    Write-Host "Output folder: $OutDir" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "Next step:" -ForegroundColor Yellow
    Write-Host "  Run 'bun run deploy' from website/ so the support Worker and static assets deploy together." -ForegroundColor White
    Write-Host ""

    # Open folder if requested or by default
    if ($Open) {
        Write-Host "Opening output folder..." -ForegroundColor Cyan
        explorer.exe $OutDir
    } else {
        Write-Host "Tip: Run with -Open flag to open the folder automatically" -ForegroundColor DarkGray
        Write-Host "     .\scripts\build_website.ps1 -Open" -ForegroundColor DarkGray
    }

} finally {
    Pop-Location
}
