# SPDX-License-Identifier: MIT
$env:JAVA_HOME = "C:\Program Files\Microsoft\jdk-17.0.17.10-hotspot"
$env:ANDROID_HOME = "C:\Android"
$env:Path = "$env:JAVA_HOME\bin;C:\Android\cmdline-tools\latest\bin;C:\Android\platform-tools;$env:Path"

Write-Host "Using Java from: $env:JAVA_HOME"
java -version

Write-Host "`nAccepting all licenses by creating license files..."

# Create licenses directory
$licensesDir = "C:\Android\licenses"
New-Item -ItemType Directory -Force -Path $licensesDir | Out-Null

# Write accepted license hashes (standard Google SDK license hashes)
@"
8933bad161af4178b1185d1a37fbf41ea5269c55
d56f5187479451eabf01fb78af6dfcb131a6481e
24333f8a63b6825ea9c5514f83c2829b004d1fee
"@ | Set-Content -Path "$licensesDir\android-sdk-license"

@"
84831b9409646a918e30573bab4c9c91346d8abd
504667f4c0de7af1a06de9f4b1727b84351f2910
"@ | Set-Content -Path "$licensesDir\android-sdk-preview-license"

@"
d975f751698a77b662f1254ddbeed3901e976f5a
"@ | Set-Content -Path "$licensesDir\intel-android-extra-license"

@"
33b6a2b64607f11b759f320ef9dff4ae5c47d97a
"@ | Set-Content -Path "$licensesDir\google-gdk-license"

@"
e9acab5b5fbb560a72cfaecber25cb4e029a2d0e
"@ | Set-Content -Path "$licensesDir\mips-android-sysimage-license"

@"
601085b94cd77f0b54ff86406957099ebe79c4d6
"@ | Set-Content -Path "$licensesDir\android-googletv-license"

@"
d0be35be5cb8e60574c8d3e5da93e0def551d3e8
"@ | Set-Content -Path "$licensesDir\android-sdk-arm-dbt-license"

Write-Host "License files created."

Write-Host "`nInstalling Android SDK components..."
& "C:\Android\cmdline-tools\latest\bin\sdkmanager.bat" --install "platform-tools" "platforms;android-35" "build-tools;35.0.0" "ndk;27.0.12077973"

Write-Host "`nDone!"
