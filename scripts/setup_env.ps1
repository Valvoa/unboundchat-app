# SPDX-License-Identifier: MIT
# Set JAVA_HOME
[Environment]::SetEnvironmentVariable('JAVA_HOME', 'C:\Program Files\Microsoft\jdk-17.0.17.10-hotspot', 'User')
Write-Host "JAVA_HOME set to: C:\Program Files\Microsoft\jdk-17.0.17.10-hotspot"

# Ensure ANDROID_HOME is set
[Environment]::SetEnvironmentVariable('ANDROID_HOME', 'C:\Android', 'User')
Write-Host "ANDROID_HOME set to: C:\Android"

# Configure Flutter to use Android SDK
$env:JAVA_HOME = "C:\Program Files\Microsoft\jdk-17.0.17.10-hotspot"
$env:Path = "$env:JAVA_HOME\bin;$HOME\flutter\flutter\bin;$env:Path"

Write-Host "`nConfiguring Flutter..."
& "$HOME\flutter\flutter\bin\flutter.bat" config --android-sdk "C:\Android"

Write-Host "`nAccepting Android licenses via Flutter..."
& "$HOME\flutter\flutter\bin\flutter.bat" doctor --android-licenses

Write-Host "`nRunning Flutter doctor..."
& "$HOME\flutter\flutter\bin\flutter.bat" doctor -v
