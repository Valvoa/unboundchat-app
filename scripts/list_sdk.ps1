# SPDX-License-Identifier: MIT
$env:JAVA_HOME = "C:\Program Files\Microsoft\jdk-17.0.17.10-hotspot"
$env:Path = "$env:JAVA_HOME\bin;$env:Path"
& "C:\Android\cmdline-tools\latest\bin\sdkmanager.bat" --list_installed
