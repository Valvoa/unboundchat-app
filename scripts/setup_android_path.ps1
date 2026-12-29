# SPDX-License-Identifier: MIT
$currentPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$androidBin = 'C:\Android\cmdline-tools\latest\bin'
$platformTools = 'C:\Android\platform-tools'

if ($currentPath -notlike "*$androidBin*") {
    $newPath = $currentPath + ";$androidBin;$platformTools"
    [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
    Write-Host "Added Android tools to PATH"
} else {
    Write-Host "Android tools already in PATH"
}
