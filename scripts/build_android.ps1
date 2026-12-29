# SPDX-License-Identifier: MIT
# Thin PowerShell entry point for the cross-platform Android build tool.
# Usage: .\scripts\build_android.ps1 [-Debug] [-Release] [-Bundle] [-All]
#   [-SkipSentryUpload] [-HermesEnvironment <off|staging|production>]

param(
    [switch]$Debug,
    [switch]$Release,
    [switch]$Bundle,
    [switch]$All,
    [switch]$SkipSentryUpload,
    [string]$HermesEnvironment = "off"
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$DartArguments = @(
    "run"
    (Join-Path $ProjectRoot "tool/build_android.dart")
)

if ($Debug) {
    $DartArguments += "--debug"
}
if ($Release) {
    $DartArguments += "--release"
}
if ($Bundle) {
    $DartArguments += "--bundle"
}
if ($All) {
    $DartArguments += "--all"
}
if ($SkipSentryUpload) {
    $DartArguments += "--skip-sentry-upload"
}
$DartArguments += "--hermes-environment=$HermesEnvironment"

Push-Location $ProjectRoot
try {
    $HasNativeErrorPreference = Test-Path Variable:PSNativeCommandUseErrorActionPreference
    if ($HasNativeErrorPreference) {
        $OriginalNativeErrorPreference = $PSNativeCommandUseErrorActionPreference
        # A nonzero native exit must reach $LASTEXITCODE before Stop can promote it.
        $PSNativeCommandUseErrorActionPreference = $false
    }
    try {
        & dart @DartArguments
        $DartExitCode = $LASTEXITCODE
    } finally {
        if ($HasNativeErrorPreference) {
            $PSNativeCommandUseErrorActionPreference = $OriginalNativeErrorPreference
        }
    }
} finally {
    Pop-Location
}

exit $DartExitCode
