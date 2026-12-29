# SPDX-License-Identifier: MIT
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('bootstrap', 'plugin-nonzero', 'pub-failure', 'missing-cli', 'cached', 'system', 'invoke-success', 'invoke-failure')]
    [string]$Scenario
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).ProviderPath
. (Join-Path $repoRoot 'scripts\sentry_cli.ps1')

# All filesystem effects stay in a disposable directory inside the worktree.
$fixture = Join-Path $repoRoot ("build\test-sentry-cli\case with spaces " + [guid]::NewGuid())
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
$cliPath = Join-Path $fixture '.dart_tool\pub\bin\sentry_dart_plugin\sentry-cli.exe'
$script:calls = @()
$originalLocation = (Get-Location).Path

function Get-Command {
    param([string]$Name, [string]$ErrorAction)
    if ($Name -ne 'sentry-cli') { throw 'Unexpected command lookup in fixture' }
    if ($Scenario -eq 'system') {
        [pscustomobject]@{ Source = 'C:\fake tools\sentry-cli.exe' }
    }
}

function dart {
    $command = $args -join ' '
    $script:calls += $command
    switch ($command) {
        'pub get' {
            Write-Output 'fake dart pub get output'
            Write-Output 'fake dependency resolution noise'
            $global:LASTEXITCODE = if ($Scenario -eq 'pub-failure') { 17 } else { 0 }
        }
        'run sentry_dart_plugin --help' {
            Write-Output 'fake dart plugin output'
            Write-Output 'fake download progress noise'
            if ($Scenario -ne 'missing-cli') {
                New-Item -ItemType File -Path $cliPath -Force | Out-Null
            }
            $global:LASTEXITCODE = if ($Scenario -eq 'plugin-nonzero') { 23 } else { 0 }
        }
        default { throw 'Unexpected dart invocation in fixture' }
    }
}

function Fake-SentryCli {
    Write-Output 'fake native output'
    Write-Output 'fake native progress noise'
    $global:LASTEXITCODE = if ($Scenario -eq 'invoke-failure') { 29 } else { 0 }
}

try {
    if ($Scenario.StartsWith('invoke-')) {
        $failure = $null
        try {
            $result = @(Invoke-RequiredSentryCli -CliPath 'Fake-SentryCli' -Arguments @('--help') -FailureMessage 'fixture CLI failed')
        } catch {
            if ($_.Exception.Message -ne 'fixture CLI failed') { throw }
            $failure = $_
        }
        if ($Scenario -eq 'invoke-failure') {
            if (-not $failure) { throw 'Sentry CLI exit code was ignored' }
        } elseif ($failure -or $result.Count -ne 0) {
            throw 'Invoke-RequiredSentryCli must send native output to the host'
        }
    } else {
        if ($Scenario -eq 'cached') {
            New-Item -ItemType File -Path $cliPath -Force | Out-Null
        }
        $failure = $null
        try {
            $result = Get-RepoSentryCli -ProjectRoot $fixture
        } catch {
            $expected = if ($Scenario -eq 'pub-failure') {
                'dart pub get failed while preparing sentry-cli'
            } elseif ($Scenario -eq 'missing-cli') {
                "Could not provision repo-local sentry-cli at $cliPath"
            } else { throw }
            if ($_.Exception.Message -ne $expected) { throw }
            $failure = $_
        }
        if ($Scenario -eq 'pub-failure' -or $Scenario -eq 'missing-cli') {
            if (-not $failure) { throw 'Bootstrap failure was not propagated' }
        } else {
            if ($result -isnot [string] -or @($result).Count -ne 1) {
                throw 'Get-RepoSentryCli must return exactly one string despite dart output'
            }
            $expected = if ($Scenario -eq 'system') { 'C:\fake tools\sentry-cli.exe' } else { $cliPath }
            if ($result -ne $expected) { throw 'Unexpected CLI path' }
        }
        $expectedCalls = if ($Scenario -eq 'system' -or $Scenario -eq 'cached') {
            ''
        } elseif ($Scenario -eq 'pub-failure') {
            'pub get'
        } else { 'pub get,run sentry_dart_plugin --help' }
        if (($script:calls -join ',') -ne $expectedCalls) { throw 'Unexpected bootstrap command sequence' }
        if ((Get-Location).Path -ne $originalLocation) { throw 'Bootstrap did not restore location' }
        if ($ErrorActionPreference -ne 'Stop') { throw 'Bootstrap did not restore error preference' }
    }
    Write-Output "PASS $Scenario"
} finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force
}
