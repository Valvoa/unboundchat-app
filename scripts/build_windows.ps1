# SPDX-License-Identifier: MIT
# Build the Microsoft Store MSIX and archive StoreOnly symbols.
# The Store signs the package on ingestion.

param(
    [switch]$SkipClean,
    [switch]$SkipSign,  # Allow an omitted manifest verification key (Store driver compatibility)
    [switch]$SkipSentryUpload,
    [switch]$StoreOnly,
    [ValidateSet("off", "production")]
    [string]$HermesEnvironment = "off",
    # powershell.exe -File passes strings; a Boolean parameter can coerce
    # the nonempty string "false" to true. Validate explicit opt-in instead.
    [ValidateSet("true", "false")]
    [string]$GuestAdmission = "false"
)

$ErrorActionPreference = "Stop"
# Public Desktop-app metadata only. Reject unsafe input before any subprocess;
# an OS environment variable must become an explicit Flutter compile-time define.
$DesktopConnectorClientId = $env:GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID
if (-not [string]::IsNullOrEmpty($DesktopConnectorClientId)) {
    if ($DesktopConnectorClientId.Length -gt 256 -or
        $DesktopConnectorClientId -cnotmatch '\A[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com\z') {
        throw 'GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID is malformed; provide only the dedicated Desktop-app public client ID.'
    }
} elseif ($HermesEnvironment -eq 'production') {
    throw 'Windows releases require GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID with the verified dedicated connector Desktop-app public client ID.'
} else {
    Write-Warning 'Desktop Google connectors are unconfigured; this compile does not qualify connector artifacts.'
}
# ValidateSet accepts case-insensitive input; Dart requires canonical values.
$HermesEnvironment = $HermesEnvironment.ToLowerInvariant()

# This script always produces a Store build, so it is always shippable. Refuse
# rather than ship verification-only crash-probe UI to the Microsoft Store.
if (Test-Path Env:\CRASH_PROBE) {
    Write-Host "ERROR: CRASH_PROBE is set in the environment. Refusing to build a shippable artifact that could contain the verification-only crash probe." -ForegroundColor Red
    exit 1
}

# Resolve the repo root relative to this script so the build runs on any machine
# (local Windows dev box or a CI runner), not just the canonical dev path.
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
# Local dev PATH hints; harmless on CI where these dirs don't exist and Flutter
# is already on PATH (e.g. via subosito/flutter-action).
$env:Path += ";$env:LOCALAPPDATA\Microsoft\WinGet\Links;$HOME\flutter\flutter\bin"

Set-Location $ProjectRoot
. "$ProjectRoot\scripts\sentry_cli.ps1"

function Resolve-ManifestKeyConfigPath {
    if (-not [string]::IsNullOrWhiteSpace($env:UPDATE_MANIFEST_KEY_PATH)) {
        return $env:UPDATE_MANIFEST_KEY_PATH
    }

    $ProfileRoot = if ($env:OS -eq 'Windows_NT') { $env:USERPROFILE } else { $HOME }
    $DefaultPath = if (-not [string]::IsNullOrWhiteSpace($ProfileRoot)) {
        Join-Path $ProfileRoot '.config/unboundchat/update-manifest-signing'
    } else {
        $null
    }
    if ($DefaultPath -and (Test-Path -LiteralPath $DefaultPath)) {
        return $DefaultPath
    }

    $LegacyPath = Join-Path $ProjectRoot 'scripts/.update-manifest-signing'
    if (Test-Path -LiteralPath $LegacyPath) {
        Write-Warning 'scripts/.update-manifest-signing is deprecated; move it to $HOME/.config/unboundchat/update-manifest-signing.'
        return $LegacyPath
    }
    return $DefaultPath
}

# ─────────────────────────────────────────────────────────────
# JAVA_HOME Detection (required by jni package for CMake)
# ─────────────────────────────────────────────────────────────
$NeedJavaDetection = $true
if ($env:JAVA_HOME -and (Test-Path "$env:JAVA_HOME\include\jni.h")) {
    Write-Host "JAVA_HOME: $($env:JAVA_HOME)" -ForegroundColor Green
    $NeedJavaDetection = $false
}

if ($NeedJavaDetection) {
    if ($env:JAVA_HOME) {
        Write-Host "JAVA_HOME ($($env:JAVA_HOME)) missing JNI headers, searching..." -ForegroundColor Yellow
    }
    $JdkSearchPaths = @(
        "C:\Program Files\Microsoft\jdk-*",
        "C:\Program Files\Eclipse Adoptium\jdk-*",
        "C:\Program Files\Java\jdk-*",
        "C:\Program Files\Java\jdk*"
    )

    $env:JAVA_HOME = $null
    foreach ($pattern in $JdkSearchPaths) {
        $found = Get-Item $pattern -ErrorAction SilentlyContinue |
            Where-Object { Test-Path "$($_.FullName)\include\jni.h" } |
            Sort-Object Name -Descending |
            Select-Object -First 1

        if ($found) {
            $env:JAVA_HOME = $found.FullName
            Write-Host "JAVA_HOME: $($env:JAVA_HOME) (auto-detected)" -ForegroundColor Green
            break
        }
    }

    if (-not $env:JAVA_HOME) {
        Write-Host "WARNING: No JDK with JNI headers found. Build may fail." -ForegroundColor Yellow
        Write-Host "  Install a JDK (e.g., Microsoft OpenJDK) or set JAVA_HOME manually." -ForegroundColor Yellow
    }
}

# Get version from pubspec.yaml
$pubspec = Get-Content "$ProjectRoot\pubspec.yaml" -Raw
if ($pubspec -match 'version:\s*(\d+\.\d+\.\d+)\+(\d+)') {
    $Version = $Matches[1]
    $BuildCode = $Matches[2]
} else {
    Write-Host "ERROR: Could not extract version from pubspec.yaml" -ForegroundColor Red
    exit 1
}

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host " UnboundChat Windows Build v$Version" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# Embed the public half of the offline manifest key in the application.
$ManifestPrivateKey = $env:UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY
if (-not $ManifestPrivateKey) {
    $ManifestKeyConfigPath = Resolve-ManifestKeyConfigPath
}
if (-not $ManifestPrivateKey -and $ManifestKeyConfigPath -and (Test-Path -LiteralPath $ManifestKeyConfigPath)) {
    Get-Content -LiteralPath $ManifestKeyConfigPath | ForEach-Object {
        if ($_ -match '^UPDATE_MANIFEST_PRIVATE_KEY=(.+)$') {
            $ManifestPrivateKey = $Matches[1].Trim()
        }
    }
}

# The Linux release tool passes only the public half to the Windows VM; the
# private key never leaves the release host.
$ManifestPublicKey = $env:UNBOUNDCHAT_UPDATE_MANIFEST_PUBLIC_KEY
if ($ManifestPublicKey -and $ManifestPublicKey -notmatch '^[A-Za-z0-9_-]{43}$') {
    throw 'Invalid update manifest public key.'
}
if (-not $ManifestPublicKey -and $ManifestPrivateKey -and $ManifestPrivateKey -ne 'REPLACE_ME') {
    $PreviousManifestPrivateKey = $env:UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY
    try {
        $env:UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY = $ManifestPrivateKey
        $PublicKeyOutput = & dart run tool/sign_update_manifest.dart public-key
        if ($LASTEXITCODE -ne 0) {
            throw "Could not derive the update manifest public key."
        }
        $ManifestPublicKey = ($PublicKeyOutput | Select-Object -Last 1).Trim()
        if ($ManifestPublicKey -notmatch '^[A-Za-z0-9_-]{43}$') {
            throw "Derived update manifest public key is invalid."
        }
    } finally {
        if ($null -eq $PreviousManifestPrivateKey) {
            Remove-Item Env:\UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY -ErrorAction SilentlyContinue
        } else {
            $env:UNBOUNDCHAT_UPDATE_MANIFEST_PRIVATE_KEY = $PreviousManifestPrivateKey
        }
    }
}
if ($ManifestPublicKey) {
    Write-Host "Update manifest verification key: EMBEDDED" -ForegroundColor Green
} elseif (-not $SkipSign) {
    Write-Host "ERROR: Update manifest signing key is required." -ForegroundColor Red
    Write-Host '  Run: dart run tool/sign_update_manifest.dart generate-key --output "$env:USERPROFILE\.config\unboundchat\update-manifest-signing"' -ForegroundColor Yellow
    exit 1
} else {
    Write-Host "Update manifest verification key: OMITTED (diagnostic build)" -ForegroundColor Yellow
}
Write-Host ""

# Clean Windows build only (preserves other platform builds)
if (-not $SkipClean) {
    if (Test-Path "build\windows") {
        Write-Host "Cleaning Windows build directory..." -ForegroundColor Yellow
        Remove-Item -Recurse -Force "build\windows"
    }
}

# Step 1: Build Flutter Windows release (with obfuscation)
Write-Host ""
Write-Host "Step 1: Building Flutter Windows release (obfuscated)..." -ForegroundColor Yellow
$SymbolDir = "$ProjectRoot\build\symbols\windows"
if (Test-Path $SymbolDir) { Remove-Item -Recurse -Force $SymbolDir }
if (-not (Test-Path $SymbolDir)) {
    New-Item -ItemType Directory -Force -Path $SymbolDir | Out-Null
}
$ObfuscationMap = "$ProjectRoot\build\symbols\windows\obfuscation.map.json"
$FlutterBuildArgs = @(
    "build",
    "windows",
    "--release",
    "--obfuscate",
    "--split-debug-info=$SymbolDir",
    "--extra-gen-snapshot-options=--save-obfuscation-map=$ObfuscationMap",
    # Preserve the Store compile used by MSIX packaging.
    "--dart-define=STORE_BUILD=true",
    "--dart-define=UNBOUND_AI_SAFETY_POLICY=store",
    "--dart-define-from-file=config/production.json"
)
if ($HermesEnvironment -eq 'off') {
    $FlutterBuildArgs += "--dart-define=UNBOUND_DISABLE_HERMES=true"
}
if ($GuestAdmission -eq 'true') {
    $FlutterBuildArgs += "--dart-define=UNBOUND_GUEST_ADMISSION=true"
}
if (-not [string]::IsNullOrEmpty($DesktopConnectorClientId)) {
    $FlutterBuildArgs += "--dart-define=GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID=$DesktopConnectorClientId"
}
if ($ManifestPublicKey) {
    $FlutterBuildArgs += "--dart-define=UNBOUNDCHAT_UPDATE_MANIFEST_PUBLIC_KEY=$ManifestPublicKey"
}
& flutter @FlutterBuildArgs

if ($LASTEXITCODE -ne 0) {
    Write-Host "Build failed!" -ForegroundColor Red
    exit 1
}

$SourceDir = "$ProjectRoot\build\windows\x64\runner\Release"

# Create release directory
$ArchiveRoot = if ($env:UNBOUND_RELEASE_OUTPUT_ROOT) { $env:UNBOUND_RELEASE_OUTPUT_ROOT } else { "$ProjectRoot\releases" }
$ReleaseDir = Join-Path $ArchiveRoot "v$Version\windows"
if (-not (Test-Path $ReleaseDir)) {
    New-Item -ItemType Directory -Force -Path $ReleaseDir | Out-Null
}

# Archive debug symbols for crash symbolication
Write-Host "  Archiving debug symbols..." -ForegroundColor Gray
$SymbolArchive = "$ReleaseDir\symbols\StoreOnly"
if (Test-Path $SymbolArchive) {
    Remove-Item -Recurse -Force $SymbolArchive
}
New-Item -ItemType Directory -Force -Path $SymbolArchive | Out-Null
Copy-Item -Recurse "$SymbolDir\*" "$SymbolArchive"
Write-Host "  Symbols archived to: $SymbolArchive" -ForegroundColor Gray

# ─── Sentry Debug Symbol Upload ─────────────────────────────────
if ($SkipSentryUpload) {
    Write-Host "  Sentry: symbol upload skipped by -SkipSentryUpload" -ForegroundColor Yellow
} else {
    Write-Host "  Uploading debug symbols to Sentry..." -ForegroundColor Cyan

    $sentryVars = Get-SentryBuildConfig -ProjectRoot $ProjectRoot
    $sentryCli = Get-RepoSentryCli -ProjectRoot $ProjectRoot
    $sentryOrg = $sentryVars['SENTRY_ORG']
    $sentryProject = $sentryVars['SENTRY_PROJECT']
    $sentryToken = $sentryVars['SENTRY_AUTH_TOKEN']
    $sentryCliGlobalArgs = Get-SentryCliGlobalArgs -Config $sentryVars

    $env:SENTRY_AUTH_TOKEN = $sentryToken

    # PS 5.1 wraps native stderr (e.g. sentry-cli's "Uploading completed"
    # progress line) as NativeCommandError, which under the script-wide
    # "Stop" preference halts the build despite a clean exit code. Drop to
    # "Continue" while invoking sentry-cli; the explicit `$LASTEXITCODE`
    # checks below do the real error handling. Restored after the block.
    $PrevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {

        # Upload Dart debug symbols
        Write-Host "    Uploading Dart debug symbols..." -ForegroundColor White
        Invoke-RequiredSentryCli `
            -CliPath $sentryCli `
            -Arguments @($sentryCliGlobalArgs + @('debug-files', 'upload', '--org', $sentryOrg, '--project', $sentryProject, $SymbolDir)) `
            -FailureMessage "Dart symbol upload failed"
        Write-Host "    Dart symbols uploaded successfully" -ForegroundColor Green

        # Upload Windows PDB files
        $WindowsPdbFiles = @(Get-ChildItem -Path $SourceDir -Filter "*.pdb" -File -Recurse -ErrorAction SilentlyContinue)
        if ($WindowsPdbFiles.Count -eq 0) {
            throw "Windows PDB files not found under $SourceDir"
        }
        Write-Host "    Uploading Windows PDB files..." -ForegroundColor White
        Invoke-RequiredSentryCli `
            -CliPath $sentryCli `
            -Arguments @($sentryCliGlobalArgs + @('debug-files', 'upload', '--org', $sentryOrg, '--project', $sentryProject, $SourceDir)) `
            -FailureMessage "Windows PDB upload failed"
        Write-Host "    Windows PDB files uploaded successfully" -ForegroundColor Green

        # Upload Dart obfuscation map
        if (Test-Path $ObfuscationMap) {
            Write-Host "    Uploading Dart obfuscation map..." -ForegroundColor White
            Invoke-RequiredSentryCli `
                -CliPath $sentryCli `
                -Arguments @($sentryCliGlobalArgs + @('debug-files', 'upload', '--org', $sentryOrg, '--project', $sentryProject, $ObfuscationMap)) `
                -FailureMessage "Dart obfuscation map upload failed"
            Write-Host "    Obfuscation map uploaded successfully" -ForegroundColor Green
        } else {
            throw "Obfuscation map not found at $ObfuscationMap"
        }
    } finally {
        # Clean up env var
        Remove-Item Env:\SENTRY_AUTH_TOKEN -ErrorAction SilentlyContinue

        # Restore the script-wide error preference now that sentry-cli is done.
        $ErrorActionPreference = $PrevEAP
    }
}

# ─────────────────────────────────────────────────────────────
# MSIX Package Creation (for Microsoft Store)
# ─────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host " Creating MSIX Package..." -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

# Update msix_version in pubspec.yaml
$MsixVersion = "$Version.0"
$pubspecContent = Get-Content "$ProjectRoot\pubspec.yaml" -Raw
$updatedPubspecContent = $pubspecContent -replace 'msix_version:\s*[\d.]+', "msix_version: $MsixVersion"
if ($updatedPubspecContent -ne $pubspecContent) {
    Set-Content "$ProjectRoot\pubspec.yaml" $updatedPubspecContent -NoNewline
}

# Create MSIX package (reuses existing Windows build)
dart run msix:create --build-windows false

if ($LASTEXITCODE -ne 0) {
    throw "MSIX creation failed!"
} else {
    # Find and copy MSIX to releases folder
    $MsixSource = Get-ChildItem -Path "$ProjectRoot\build\windows" -Filter "*.msix" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1

    if ($MsixSource) {
        $MsixDest = "$ReleaseDir\UnboundChat-$Version+$BuildCode-store.msix"
        Copy-Item $MsixSource.FullName $MsixDest -Force

        $MsixSize = [math]::Round((Get-Item $MsixDest).Length / 1MB, 2)
        Write-Host ""
        Write-Host "  MSIX Package: $MsixDest" -ForegroundColor White
        Write-Host "  Size:         $MsixSize MB" -ForegroundColor White
    } else {
        throw "MSIX creation reported success but produced no package."
    }
}

Write-Host ""
Write-Host "========================================" -ForegroundColor Green
Write-Host " All Windows packages complete!" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Output folder: $ReleaseDir" -ForegroundColor White
Write-Host ""
