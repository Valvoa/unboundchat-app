# SPDX-License-Identifier: MIT
$env:Path += ";$env:LOCALAPPDATA\Microsoft\WinGet\Links"
Set-Location (Join-Path $PSScriptRoot '..\packages\flutter_tts\windows')
nuget restore packages.config -PackagesDirectory packages
