<#
  Install the current release APK onto the connected emulator and start the app.
  Usage: powershell -File P:\flutter_app\tool\run-emulator.ps1
#>
$ErrorActionPreference = 'Stop'
$adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
$apk = 'P:\flutter_app\build\app\outputs\flutter-apk\app-x86_64-release.apk'
& $adb install -r $apk
if ($LASTEXITCODE -ne 0) { throw "install failed" }
& $adb shell am start -n com.polyhrom.poly_music/.MainActivity
Write-Output "app started"
