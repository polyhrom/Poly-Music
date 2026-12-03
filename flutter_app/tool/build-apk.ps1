# Release APK build for agents (opencode/Qwen) — never hangs the caller.
#
# Gradle leaves a daemon running that inherits the build's stdout. Piping
# `flutter build` / `gradlew` straight into the agent (or into Select-String) keeps
# that pipe open forever, so the agent's shell call never returns (seen 2026-10-10:
# 105 min). Here the daemon is off and all output goes to a file via cmd, so only
# this script's own short summary reaches the caller.
#
# Usage (from anywhere):  powershell -File P:\flutter_app\tool\build-apk.ps1
# Result: last lines of the log + APK paths; full log in build-apk.log next to it.
$ErrorActionPreference = 'Stop'
if (-not (Test-Path 'P:\flutter_app')) {
    subst P: "$env:USERPROFILE\Desktop\Проекты\Плеер" | Out-Null
}
$log = 'P:\flutter_app\tool\build-apk.log'
$env:PATH = "$env:USERPROFILE\dev\flutter\bin;$env:PATH"
$env:GRADLE_OPTS = '-Dorg.gradle.daemon=false'
$remapFlags = "--remap-path-prefix=P:\=/src --remap-path-prefix=$env:USERPROFILE=/u"
$env:RUSTFLAGS = if ($env:RUSTFLAGS) { "$($env:RUSTFLAGS) $remapFlags" } else { $remapFlags }
# Gradle can treat the cargokit task as up to date and ship a stale Rust library
# (1.3.3 hung on the splash screen) - drop its outputs so Rust is always rebuilt.
Remove-Item -Recurse -Force -ErrorAction SilentlyContinue 'P:\flutter_app\build\poly_core'
# Flutter's `trackSharedBuildDirectory` deletes every file in `flutter_assets` when
# switching between path aliases (`C:\pleer\flutter_app` vs `P:\flutter_app` vs
# `C:\Users\...`), and `aot_android_asset_bundle.stamp` then skips recreating them
# because only input hashes are checked (1.4.51 shipped with 0 fonts/icons).
# Dropping `.last_build_id` and `aot_android_asset_bundle.stamp` forces `copy_assets`
# to populate `flutter_assets` cleanly on every release build without cross-alias wipes.
Remove-Item -Force -ErrorAction SilentlyContinue 'P:\flutter_app\build\app\intermediates\flutter\release\.last_build_id'
Get-ChildItem -Path 'P:\flutter_app\.dart_tool\flutter_build' -Filter 'aot_android_asset_bundle.stamp' -Recurse -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
if (-not (Test-Path 'P:\flutter_app\build\app\intermediates\flutter\release\flutter_assets\fonts\MaterialIcons-Regular.otf')) {
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue 'P:\flutter_app\build\app\intermediates\flutter\release\flutter_assets'
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue 'P:\flutter_app\build\app\intermediates\assets\release'
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue 'P:\flutter_app\build\app\intermediates\compressed_assets\release'
}
Push-Location 'P:\flutter_app'
try {
    New-Item -ItemType Directory -Force -Path 'P:\flutter_app\build\symbols\android' | Out-Null
    cmd /c "flutter build apk --release --obfuscate --split-debug-info=build/symbols/android --split-per-abi --target-platform android-arm64,android-x64 > `"$log`" 2>&1"
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}
Get-Content $log -Tail 15
if ($code -ne 0) { Write-Output "BUILD FAILED (exit $code), full log: $log"; exit $code }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$apks = Get-ChildItem 'P:\flutter_app\build\app\outputs\flutter-apk\*-release.apk'
if (-not $apks) { Write-Output "BUILD FAILED: no release APKs produced"; exit 1 }
foreach ($apk in $apks) {
    $zip = [System.IO.Compression.ZipFile]::OpenRead($apk.FullName)
    try {
        foreach ($req in @(
            'assets/flutter_assets/FontManifest.json',
            'assets/flutter_assets/fonts/MaterialIcons-Regular.otf',
            'assets/flutter_assets/assets/fonts/Onest.ttf'
        )) {
            $entry = $zip.GetEntry($req)
            if ($null -eq $entry -or $entry.Length -lt 32) {
                Write-Output "BUILD FAILED: missing or empty $req in $($apk.Name)"
                exit 1
            }
        }
    } finally {
        $zip.Dispose()
    }
    "APK: $($apk.FullName)"
}
