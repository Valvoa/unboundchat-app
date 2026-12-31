# SPDX-License-Identifier: MIT
# Run from a prepared Windows checkout. Only synthetic data in a new directory.
# Two intentionally terminated Flutter test workers must leave complete siblings.
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Windows with DPAPI required' }
Push-Location (Join-Path $PSScriptRoot '..')
$root = Join-Path ([IO.Path]::GetTempPath()) ('desktop-probe-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $flags = @('--no-pub', '--dart-define-from-file=config/production.json', '--dart-define=UNBOUND_DISABLE_HERMES=true')
    & flutter test @flags test/unit/core/storage/desktop_storage_test.dart
    if ($LASTEXITCODE -ne 0) { throw 'Storage protocol tests failed' }
    foreach ($stage in @('preferences', 'protected', 'verify', 'half', 'short')) {
        $argsForTest = $flags + @("--dart-define=PROBE_ROOT=$root", "--dart-define=PROBE_STAGE=$stage")
        & flutter test @argsForTest test/unit/core/storage/desktop_storage_test.dart
        if ($stage -in @('verify', 'half', 'short')) {
            if ($LASTEXITCODE -ne 0) { throw "Storage verification failed ($stage)" }
        } elseif ($LASTEXITCODE -eq 0 -or !(Test-Path -LiteralPath (Join-Path $root "$stage.ready"))) {
            throw "Worker did not terminate at the requested flush boundary ($stage)"
        }
    }
    Write-Output 'Windows desktop storage probe passed'
} finally {
    Pop-Location
    if (Test-Path -LiteralPath $root) { Remove-Item -Recurse -Force -LiteralPath $root }
}
