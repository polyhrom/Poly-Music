# Packs P:\flutter_app\build\windows\x64\runner\Release + VC++ 2022 CRT redist DLLs
# into one self-contained standalone GUI executable:
#   P:\flutter_app\dist\PolyMusic.exe
#
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File P:\flutter_app\tool\pack-windows-exe.ps1
$ErrorActionPreference = 'Stop'

if (-not (Test-Path 'P:\flutter_app')) {
    subst P: "$env:USERPROFILE\Desktop\Проекты\Плеер" | Out-Null
}

$env:PATH = "$env:USERPROFILE\dev\flutter\bin;$env:USERPROFILE\.cargo\bin;$env:PATH"
$env:CARGO_TERM_COLOR = 'never'

$crateDir = 'P:\flutter_app\windows\single_exe'
$stubTargetDir = 'P:\flutter_app\build\windows\single_exe_target'
$packerTargetDir = 'P:\flutter_app\build\windows\single_exe_packer_target'
$releaseDir = 'P:\flutter_app\build\windows\x64\runner\Release'
$outExe = 'P:\flutter_app\dist\PolyMusic.exe'

foreach ($req in @(
    (Join-Path $releaseDir 'poly_music.exe'),
    (Join-Path $releaseDir 'poly_core.dll'),
    (Join-Path $releaseDir 'flutter_windows.dll'),
    (Join-Path $releaseDir 'data\flutter_assets\FontManifest.json')
)) {
    if (-not (Test-Path $req) -or (Get-Item $req).Length -lt 32) {
        throw "Missing Release build artifact: $req. Run build-windows.ps1 first."
    }
}

$vcRedist = Get-ChildItem 'C:\Program Files*\Microsoft Visual Studio' -Recurse -Filter 'vcruntime140.dll' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match 'VC\\Redist\\MSVC\\.*\\x64\\Microsoft\.VC.*\.CRT' -and $_.FullName -notmatch 'onecore|spectre' } |
    Select-Object -First 1
$vcRedistDir = if ($vcRedist) { $vcRedist.DirectoryName } else { '' }

Push-Location $crateDir
try {
    # Build poly_stub with static CRT so PolyMusic.exe runs even without VC++ Redist installed,
    # and strip local build paths from embedded panic/metadata strings.
    $prevRustFlags = $env:RUSTFLAGS
    $env:RUSTFLAGS = "-C target-feature=+crt-static --remap-path-prefix=P:\=/src --remap-path-prefix=$env:USERPROFILE=/u"
    try {
        & cargo build --release --bin poly_stub --target-dir $stubTargetDir
        if ($LASTEXITCODE -ne 0) {
            throw "cargo build poly_stub failed (exit $LASTEXITCODE)"
        }
    } finally {
        $env:RUSTFLAGS = $prevRustFlags
    }

    # Build poly_packer in its own target directory (default CRT).
    & cargo build --release --bin poly_packer --target-dir $packerTargetDir
    if ($LASTEXITCODE -ne 0) {
        throw "cargo build poly_packer failed (exit $LASTEXITCODE)"
    }
} finally {
    Pop-Location
}

$stubExe = Join-Path $stubTargetDir 'release\poly_stub.exe'
$packerExe = Join-Path $packerTargetDir 'release\poly_packer.exe'
if (-not (Test-Path $stubExe)) { throw "Missing stub exe: $stubExe" }
if (-not (Test-Path $packerExe)) { throw "Missing packer exe: $packerExe" }

# Verify outer stub has zero dynamic VC++ CRT dependency.
$stubAscii = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($stubExe))
if ($stubAscii -match '(?i)vcruntime140\.dll|msvcp140\.dll') {
    throw "poly_stub.exe unexpectedly imports dynamic VC++ CRT DLLs!"
}

$packArgs = @($stubExe, $releaseDir, $outExe)
if ($vcRedistDir) { $packArgs += $vcRedistDir }

& $packerExe @packArgs
if ($LASTEXITCODE -ne 0) {
    throw "poly_packer failed (exit $LASTEXITCODE)"
}

$info = Get-Item $outExe
Write-Output ("SINGLE_EXE: {0} ({1} bytes / {2:N2} MB)" -f $info.FullName, $info.Length, ($info.Length / 1MB))
