# Release Windows build for agents — never hangs the caller and writes full logs to disk.
#
# Usage (from anywhere):  powershell -NoProfile -ExecutionPolicy Bypass -File P:\flutter_app\tool\build-windows.ps1
# Result: last 20 lines of the log + poly_music.exe and poly_core.dll paths/sizes; full log in build-windows.log.
$ErrorActionPreference = 'Stop'

if (-not (Test-Path 'P:\flutter_app')) {
    subst P: "$env:USERPROFILE\Desktop\Проекты\Плеер" | Out-Null
}

$log = 'P:\flutter_app\tool\build-windows.log'
$env:PATH = "$env:USERPROFILE\dev\flutter\bin;$env:USERPROFILE\.cargo\bin;$env:PATH"
$env:CARGO_TERM_COLOR = 'never'
$remapFlags = "--remap-path-prefix=P:\=/src --remap-path-prefix=$env:USERPROFILE=/u"
$env:RUSTFLAGS = if ($env:RUSTFLAGS) { "$($env:RUSTFLAGS) $remapFlags" } else { $remapFlags }

function Ensure-WindowsPluginJunctions {
    $depsFile = 'P:\flutter_app\.flutter-plugins-dependencies'
    if (-not (Test-Path $depsFile)) { return }
    $deps = Get-Content $depsFile -Raw | ConvertFrom-Json
    foreach ($plat in @('windows', 'linux')) {
        $platDir = Join-Path 'P:\flutter_app' $plat
        if (-not (Test-Path $platDir)) { continue }
        $list = $deps.plugins.$plat
        if (-not $list) { continue }
        $symlinkDir = Join-Path $platDir 'flutter\ephemeral\.plugin_symlinks'
        if (-not (Test-Path $symlinkDir)) {
            New-Item -ItemType Directory -Path $symlinkDir -Force | Out-Null
        }
        foreach ($p in $list) {
            $link = Join-Path $symlinkDir $p.name
            if (-not (Test-Path $link)) {
                $target = ($p.path).TrimEnd('\')
                cmd /c "mklink /J `"$link`" `"$target`" > nul"
                if ($LASTEXITCODE -ne 0) {
                    throw "Failed to create plugin junction: $link -> $target"
                }
            }
        }
    }
}

Get-Process -Name poly_music -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path -like '*flutter_app\build\windows*' } | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400

Push-Location 'P:\flutter_app'
try {
    cmd /c "flutter pub get > nul 2>&1"
    Ensure-WindowsPluginJunctions
    cmd /c "flutter pub get > `"$log`" 2>&1"
    $code = $LASTEXITCODE
    if ($code -eq 0) {
        New-Item -ItemType Directory -Force -Path 'P:\flutter_app\build\symbols\windows' | Out-Null
        cmd /c "flutter build windows --release --obfuscate --split-debug-info=build/symbols/windows >> `"$log`" 2>&1"
        $code = $LASTEXITCODE
    }
} finally {
    Pop-Location
}

if (Test-Path $log) {
    Get-Content $log -Tail 20
}
if ($code -ne 0) {
    Write-Output "BUILD FAILED (exit $code), full log: $log"
    exit $code
}

$releaseDir = 'P:\flutter_app\build\windows\x64\runner\Release'
$exePath = Join-Path $releaseDir 'poly_music.exe'
$dllPath = Join-Path $releaseDir 'poly_core.dll'
$flutterDllPath = Join-Path $releaseDir 'flutter_windows.dll'
$fontManifestPath = Join-Path $releaseDir 'data\flutter_assets\FontManifest.json'

foreach ($req in @($exePath, $dllPath, $flutterDllPath, $fontManifestPath)) {
    if (-not (Test-Path $req) -or (Get-Item $req).Length -lt 32) {
        Write-Output "BUILD FAILED: missing or empty $req"
        exit 1
    }
}

$exeInfo = Get-Item $exePath
$dllInfo = Get-Item $dllPath
"EXE: $($exeInfo.FullName) ($($exeInfo.Length) bytes)"
"DLL: $($dllInfo.FullName) ($($dllInfo.Length) bytes)"

$packScript = 'P:\flutter_app\tool\pack-windows-exe.ps1'
if (Test-Path $packScript) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File $packScript
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}
