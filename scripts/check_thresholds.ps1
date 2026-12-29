# SPDX-License-Identifier: MIT
# Codebase Cleanup Quality Thresholds — compatibility wrapper.
# Usage: .\scripts\check_thresholds.ps1 [-Detail] [-CheckCoverage]
#
# The gate itself now lives in tool/check_thresholds.dart. This file exists so
# that scripts\run_tests.ps1 (step 5) and any muscle-memory invocation keep
# working; it forwards its switches and propagates the exit code unchanged.
#
# Why the logic moved:
#
#   1. It required PowerShell, which is a hand-installed dependency on the
#      Linux dev host and absent almost everywhere else, so half the metrics
#      could not be checked at all on most machines.
#   2. It had no tests, and two silent under-measurements had accumulated:
#      file length was computed with `Measure-Object -Line`, which discards
#      blank lines and hid five files over 1,500 lines;
#      and the debugPrint / print / l10n-TODO counters aggregated
#      `Select-String -AllMatches` results per LINE rather than per match, so
#      two occurrences on one line counted as one. Both are the same class of
#      defect: a gate that under-reports is worse than no gate, because it
#      turns an unnoticed regression into a green tick.
#
# The Dart implementation is covered by fixture tests in
# test/unit/tooling/check_thresholds_test.dart, which assert each metric
# against hand-counted known values — including a file whose real line count
# exceeds 1,500 while its non-blank count does not, and two matches on one
# line. Those tests are the durable guarantee that replaced this script.
#
# Baselines live in tool/thresholds_baseline.json, which carries the full
# per-metric history that used to sit in this file's $Baselines hashtable.

param(
    [switch]$Detail,
    [switch]$CheckCoverage
)

$ErrorActionPreference = "Stop"

# Resolve the project root relative to this script so the check works from both
# the master worktree and any feature worktree.
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $ProjectRoot

$dartCommand = Get-Command dart -ErrorAction SilentlyContinue
if (-not $dartCommand) {
    Write-Host ""
    Write-Host "  dart is required for the thresholds gate but was not found." -ForegroundColor Red
    Write-Host ""
    exit 1
}

$gateArgs = @('run', 'tool/check_thresholds.dart')
if ($Detail) { $gateArgs += '--detail' }
if ($CheckCoverage) { $gateArgs += '--check-coverage' }

& dart @gateArgs
exit $LASTEXITCODE
