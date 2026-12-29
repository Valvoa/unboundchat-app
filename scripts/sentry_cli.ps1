# SPDX-License-Identifier: MIT
# Shared Sentry CLI helpers for Windows/PowerShell release builds.

function Get-SentryBuildConfig {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot
    )

    $configPath = Join-Path $ProjectRoot "scripts\.sentryconfig"
    if (-not (Test-Path $configPath)) {
        throw "Sentry upload requires $configPath. Copy scripts\.sentryconfig.template and fill it in, or pass the build script's -SkipSentryUpload flag for intentional local-only builds."
    }

    $config = @{}
    Get-Content $configPath | ForEach-Object {
        if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.+?)\s*$') {
            $config[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
        }
    }

    $missing = @()
    foreach ($key in @('SENTRY_ORG', 'SENTRY_PROJECT', 'SENTRY_AUTH_TOKEN')) {
        if (-not $config[$key]) {
            $missing += $key
        }
    }
    if ($missing.Count -gt 0) {
        throw "Sentry config is missing required value(s): $($missing -join ', ')"
    }

    return $config
}

function Get-RepoSentryCli {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot
    )

    # Prefer a system-installed sentry-cli (e.g. provisioned on CI via
    # `npm i -g @sentry/cli`). The sentry_dart_plugin bootstrap below is fragile
    # on fresh machines, so a real CLI on PATH is used first when available.
    $systemCli = Get-Command sentry-cli -ErrorAction SilentlyContinue
    if ($systemCli) {
        return $systemCli.Source
    }

    $cliPath = Join-Path $ProjectRoot ".dart_tool\pub\bin\sentry_dart_plugin\sentry-cli.exe"
    if (Test-Path $cliPath) {
        return $cliPath
    }

    Write-Host "  Sentry: bootstrapping repo-local sentry-cli via sentry_dart_plugin..." -ForegroundColor Cyan
    Push-Location $ProjectRoot
    try {
        # Keep native progress output out of the returned CLI path.
        dart pub get | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "dart pub get failed while preparing sentry-cli"
        }

        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            # The plugin downloads the pinned sentry-cli before validating
            # upload configuration. This command may exit non-zero when it has
            # no upload config, so the file existence check below is the source
            # of truth for bootstrap success.
            dart run sentry_dart_plugin --help | Out-Host
        } finally {
            $ErrorActionPreference = $previousErrorActionPreference
        }
    } finally {
        Pop-Location
    }

    if (Test-Path $cliPath) {
        return $cliPath
    }

    throw "Could not provision repo-local sentry-cli at $cliPath"
}

function Invoke-RequiredSentryCli {
    param(
        [Parameter(Mandatory = $true)]
        [string]$CliPath,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [Parameter(Mandatory = $true)]
        [string]$FailureMessage
    )

    & $CliPath @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw $FailureMessage
    }
}

function Get-SentryCliGlobalArgs {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Config
    )

    $args = @()
    if ($Config['SENTRY_URL']) {
        $args += @('--url', $Config['SENTRY_URL'])
    }
    return $args
}
