# SPDX-License-Identifier: MIT
$env:JAVA_HOME = "C:\Program Files\Microsoft\jdk-17.0.17.10-hotspot"
$env:Path = "$env:JAVA_HOME\bin;$env:Path"

Write-Host "Installing Android SDK 36 and BuildTools 28.0.3..."
& "C:\Android\cmdline-tools\latest\bin\sdkmanager.bat" --install "platforms;android-36" "build-tools;28.0.3"

Write-Host "`nDone! Run 'flutter doctor' again to verify."
