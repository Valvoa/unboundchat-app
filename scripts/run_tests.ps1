# SPDX-License-Identifier: MIT
# Run Tests & Quality Checks (Pre-Build Quality Gate)
# Usage: .\scripts\run_tests.ps1 [-SkipAnalyze] [-SkipFormat] [-SkipThresholds] [-SkipDartdoc] [-SkipCoverage] [-Filter <pattern>]
#
# This script:
#   1. Validates the offline design-system preview contract
#   2. Runs dart format check (--set-exit-if-changed)
#   3. Runs flutter analyze
#   4. Runs flutter test --coverage (omit with -SkipCoverage)
#   5. Runs scripts\check_thresholds.ps1 -CheckCoverage (omit with -SkipCoverage)
#   6. Runs scripts\check_dartdoc.ps1 (class-level dartdoc coverage)
#   7. Reports pass/fail summary with timing
#
# Coverage is generated AND gated by default. -SkipCoverage flips
# both step 4 and step 5 back to the pre-gate behaviour; useful for
# fast local iteration. CI / pre-commit should run with coverage.
#
# Use as a quality gate before builds:
#   .\scripts\run_tests.ps1 && .\scripts\build_windows.ps1

param(
    [switch]$SkipAnalyze,     # Skip static analysis
    [switch]$SkipFormat,      # Skip format check
    [switch]$SkipThresholds,  # Skip cleanup threshold check
    [switch]$SkipDartdoc,     # Skip dartdoc coverage check
    [switch]$SkipCoverage,    # Skip coverage generation & gate (fast local path)
    [switch]$Bench,           # Optionally run the keyed agent benchmark
    [string]$Filter           # Only run tests matching pattern (e.g. "widget", "unit")
)

$ErrorActionPreference = "Stop"
# Resolve project root relative to this script so the gate works from
# the master worktree and any feature worktree (each worktree has its
# own scripts/ copy). Previously hardcoded to the master path, which
# meant feature worktrees ran the master worktree's scripts and missed
# any new ratchets — see check_thresholds.ps1 for the same fix.
$ProjectRoot = (Resolve-Path "$PSScriptRoot\..").Path
$env:Path += ";$HOME\flutter\flutter\bin"

Set-Location $ProjectRoot

$StartTime = Get-Date
$Steps = @()
$Failed = $false

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  UnboundChat Quality Gate" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# ─────────────────────────────────────────────────────────────
# Step 1: Design Preview Contract
# ─────────────────────────────────────────────────────────────
Write-Host "[1/6] Checking design preview contract..." -ForegroundColor Yellow
$designStart = Get-Date
try {
    & dart run tool/check_design_preview.dart
    if ($LASTEXITCODE -ne 0) { throw "design preview contract failed" }
    $designTime = [math]::Round(((Get-Date) - $designStart).TotalSeconds, 1)
    Write-Host "  PASS  ($($designTime)s)" -ForegroundColor Green
    $Steps += @{ Name = "Design preview"; Status = "PASS"; Time = $designTime }
} catch {
    $designTime = [math]::Round(((Get-Date) - $designStart).TotalSeconds, 1)
    Write-Host "  FAIL  ($($designTime)s)" -ForegroundColor Red
    $Steps += @{ Name = "Design preview"; Status = "FAIL"; Time = $designTime }
    $Failed = $true
}
Write-Host ""

# ─────────────────────────────────────────────────────────────
# Step 2: Format Check
# ─────────────────────────────────────────────────────────────
if (-not $SkipFormat) {
    Write-Host "[2/6] Checking formatting..." -ForegroundColor Yellow
    $fmtStart = Get-Date
    # Native commands never throw on non-zero exit; the gate must check
    # $LASTEXITCODE explicitly; older versions of this gate silently reported
    # PASS for native-command failures in the early steps.
    try {
        $output = dart format --output=none --set-exit-if-changed --line-length=80 lib/ test/ tool/check_design_preview.dart 2>&1
        if ($LASTEXITCODE -ne 0) { throw "format check failed" }
        $fmtTime = [math]::Round(((Get-Date) - $fmtStart).TotalSeconds, 1)
        Write-Host "  PASS  ($($fmtTime)s)" -ForegroundColor Green
        $Steps += @{ Name = "Format"; Status = "PASS"; Time = $fmtTime }
    } catch {
        $fmtTime = [math]::Round(((Get-Date) - $fmtStart).TotalSeconds, 1)
        Write-Host "  FAIL  ($($fmtTime)s)" -ForegroundColor Red
        if ($output) { $output | Write-Host }
        Write-Host "  Run: dart format --line-length=80 lib/ test/ tool/check_design_preview.dart" -ForegroundColor DarkGray
        $Steps += @{ Name = "Format"; Status = "FAIL"; Time = $fmtTime }
        $Failed = $true
    }
    Write-Host ""
} else {
    Write-Host "[2/6] Format check... SKIPPED" -ForegroundColor DarkGray
    Write-Host ""
}

# ─────────────────────────────────────────────────────────────
# Step 3: Static Analysis
# ─────────────────────────────────────────────────────────────
if (-not $SkipAnalyze) {
    Write-Host "[3/6] Running analyzer..." -ForegroundColor Yellow
    $analyzeStart = Get-Date
    try {
        & "$PSScriptRoot\check_vendored_packages.ps1"
        flutter analyze 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "analyzer reported issues" }
        $analyzeTime = [math]::Round(((Get-Date) - $analyzeStart).TotalSeconds, 1)
        Write-Host "  PASS  ($($analyzeTime)s)" -ForegroundColor Green
        $Steps += @{ Name = "Analyze"; Status = "PASS"; Time = $analyzeTime }
    } catch {
        $analyzeTime = [math]::Round(((Get-Date) - $analyzeStart).TotalSeconds, 1)
        Write-Host "  FAIL  ($($analyzeTime)s)" -ForegroundColor Red
        # Re-run to show errors
        flutter analyze
        $Steps += @{ Name = "Analyze"; Status = "FAIL"; Time = $analyzeTime }
        $Failed = $true
    }
    Write-Host ""
} else {
    Write-Host "[3/6] Static analysis... SKIPPED" -ForegroundColor DarkGray
    Write-Host ""
}

# ─────────────────────────────────────────────────────────────
# Step 4: Tests
# ─────────────────────────────────────────────────────────────
Write-Host "[4/6] Running tests..." -ForegroundColor Yellow
$testStart = Get-Date

$testArgs = @("test", "--reporter", "compact")
if (-not $SkipCoverage) {
    $testArgs += "--coverage"
}
if ($Filter) {
    # Filter by directory path (e.g. "widget", "unit", "integration")
    $testArgs += "test/$Filter/"
}

try {
    & flutter @testArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter test failed" }
    $testTime = [math]::Round(((Get-Date) - $testStart).TotalSeconds, 1)
    Write-Host ""
    Write-Host "  PASS  ($($testTime)s)" -ForegroundColor Green
    $Steps += @{ Name = "Tests"; Status = "PASS"; Time = $testTime }
} catch {
    $testTime = [math]::Round(((Get-Date) - $testStart).TotalSeconds, 1)
    Write-Host ""
    Write-Host "  FAIL  ($($testTime)s)" -ForegroundColor Red
    $Steps += @{ Name = "Tests"; Status = "FAIL"; Time = $testTime }
    $Failed = $true
}
Write-Host ""

# ─────────────────────────────────────────────────────────────
# Step 5: Cleanup Thresholds (ratchet check)
# ─────────────────────────────────────────────────────────────
if (-not $SkipThresholds) {
    Write-Host "[5/6] Checking cleanup thresholds..." -ForegroundColor Yellow
    $thresholdStart = Get-Date
    # Pair the coverage gate to the test-run mode: when step 4 ran
    # with --coverage, step 5 honours the coverage floors too. When
    # step 4 skipped coverage, step 5 has nothing to check against
    # so the gate sits out. PowerShell switch-splatting requires
    # a hashtable; an array of "-CheckCoverage" silently binds as
    # a positional arg and the switch reads as $false.
    $thresholdArgs = @{}
    if (-not $SkipCoverage) { $thresholdArgs.CheckCoverage = $true }
    try {
        & "$ProjectRoot\scripts\check_thresholds.ps1" @thresholdArgs
        if ($LASTEXITCODE -ne 0) { throw "thresholds regressed" }
        $thresholdTime = [math]::Round(((Get-Date) - $thresholdStart).TotalSeconds, 1)
        Write-Host "  PASS  ($($thresholdTime)s)" -ForegroundColor Green
        $Steps += @{ Name = "Thresholds"; Status = "PASS"; Time = $thresholdTime }
    } catch {
        $thresholdTime = [math]::Round(((Get-Date) - $thresholdStart).TotalSeconds, 1)
        Write-Host "  FAIL  ($($thresholdTime)s)" -ForegroundColor Red
        $Steps += @{ Name = "Thresholds"; Status = "FAIL"; Time = $thresholdTime }
        $Failed = $true
    }
    Write-Host ""
} else {
    Write-Host "[5/6] Threshold check... SKIPPED" -ForegroundColor DarkGray
    Write-Host ""
}

# ─────────────────────────────────────────────────────────────
# Step 6: Dartdoc Coverage (Phase 14b ratchet)
# ─────────────────────────────────────────────────────────────
if (-not $SkipDartdoc) {
    Write-Host "[6/6] Checking dartdoc coverage..." -ForegroundColor Yellow
    $dartdocStart = Get-Date
    try {
        & "$ProjectRoot\scripts\check_dartdoc.ps1"
        if ($LASTEXITCODE -ne 0) { throw "dartdoc regressed" }
        $dartdocTime = [math]::Round(((Get-Date) - $dartdocStart).TotalSeconds, 1)
        Write-Host "  PASS  ($($dartdocTime)s)" -ForegroundColor Green
        $Steps += @{ Name = "Dartdoc"; Status = "PASS"; Time = $dartdocTime }
    } catch {
        $dartdocTime = [math]::Round(((Get-Date) - $dartdocStart).TotalSeconds, 1)
        Write-Host "  FAIL  ($($dartdocTime)s)" -ForegroundColor Red
        $Steps += @{ Name = "Dartdoc"; Status = "FAIL"; Time = $dartdocTime }
        $Failed = $true
    }
    Write-Host ""
} else {
    Write-Host "[6/6] Dartdoc check... SKIPPED" -ForegroundColor DarkGray
    Write-Host ""
}

# ─────────────────────────────────────────────────────────────
# Optional: Keyed agent benchmark (not part of the existing six steps)
# ─────────────────────────────────────────────────────────────
if ($Bench) {
    if ([string]::IsNullOrWhiteSpace($env:OPENROUTER_API_KEY)) {
        Write-Host "Agent benchmark... SKIPPED (OPENROUTER_API_KEY is not set)" -ForegroundColor DarkGray
        Write-Host ""
    } else {
        Write-Host "Running agent benchmark..." -ForegroundColor Yellow
        $benchStart = Get-Date
        try {
            & flutter test test/bench/ -j 1
            if ($LASTEXITCODE -ne 0) { throw "agent benchmark failed" }

            $scorecard = Get-ChildItem "$ProjectRoot\reports\agent_bench\scorecard_*.json" -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -ge $benchStart } |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1
            $baselinePath = if (-not [string]::IsNullOrWhiteSpace($env:BENCH_BASELINE)) {
                $env:BENCH_BASELINE
            } else {
                "$ProjectRoot\reports\agent_bench\baseline.json"
            }
            if ($scorecard -and (Test-Path -LiteralPath $baselinePath)) {
                $current = Get-Content -LiteralPath $scorecard.FullName -Raw | ConvertFrom-Json
                $baseline = Get-Content -LiteralPath $baselinePath -Raw | ConvertFrom-Json
                # Allow about one flaky task of noise in the 38-task suite.
                if ($null -ne $current.aggregate.machinePassRate -and
                    $null -ne $baseline.aggregate.machinePassRate -and
                    [double]$current.aggregate.machinePassRate -lt ([double]$baseline.aggregate.machinePassRate - 0.03)) {
                    throw "agent benchmark machinePassRate regressed"
                }
            }

            $benchTime = [math]::Round(((Get-Date) - $benchStart).TotalSeconds, 1)
            Write-Host "  PASS  ($($benchTime)s)" -ForegroundColor Green
            $Steps += @{ Name = "Agent benchmark"; Status = "PASS"; Time = $benchTime }
        } catch {
            $benchTime = [math]::Round(((Get-Date) - $benchStart).TotalSeconds, 1)
            Write-Host "  FAIL  ($($benchTime)s)" -ForegroundColor Red
            Write-Host "  $($_.Exception.Message)" -ForegroundColor Red
            $Steps += @{ Name = "Agent benchmark"; Status = "FAIL"; Time = $benchTime }
            $Failed = $true
        }
        Write-Host ""
    }
}

# ─────────────────────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────────────────────
$TotalTime = [math]::Round(((Get-Date) - $StartTime).TotalSeconds, 1)

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  Results" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

foreach ($step in $Steps) {
    $icon = if ($step.Status -eq "PASS") { "[PASS]" } else { "[FAIL]" }
    $color = if ($step.Status -eq "PASS") { "Green" } else { "Red" }
    Write-Host "  $icon $($step.Name) ($($step.Time)s)" -ForegroundColor $color
}

Write-Host ""
Write-Host "  Total: $($TotalTime)s" -ForegroundColor White

if ($Failed) {
    Write-Host ""
    Write-Host "  QUALITY GATE FAILED" -ForegroundColor Red
    Write-Host "  Fix issues above before building." -ForegroundColor DarkGray
    Write-Host ""
    exit 1
} else {
    Write-Host ""
    Write-Host "  ALL CHECKS PASSED" -ForegroundColor Green
    Write-Host "  Ready to build." -ForegroundColor DarkGray
    Write-Host ""
    exit 0
}
