# Downloads yt-dlp.exe and ffmpeg.exe into bin/ with SHA-256 and binary header verification.
# Windows-only helper for local desktop development / installer bundling.
# Keep this file plain ASCII so Windows PowerShell 5.1 parses it without UTF-8 BOM issues.
#
# Run from repo root:
#   powershell -File scripts/fetch-binaries.ps1
param(
    [string]$YtDlpVersion = "2025.03.31",
    [string]$YtDlpSha256 = $env:POLY_YTDLP_SHA256,
    [string]$FfmpegZipSha256 = $env:POLY_FFMPEG_SHA256
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Resolve-ExpectedSha256 {
    param(
        [string]$PinnedHash,
        [string]$ManifestUrl,
        [string]$AssetName
    )
    if ($PinnedHash -and $PinnedHash.Trim().Length -gt 0) {
        $clean = $PinnedHash.Trim().ToLowerInvariant()
        if ($clean -notmatch "^[0-9a-f]{64}$") {
            throw "Invalid pinned SHA-256 digest for ${AssetName}: '$PinnedHash'"
        }
        return $clean
    }
    Write-Host "Fetching official SHA-256 manifest for $AssetName..."
    $manifest = (Invoke-WebRequest -Uri $ManifestUrl -UseBasicParsing).Content
    if ($manifest -is [byte[]]) {
        $manifest = [System.Text.Encoding]::UTF8.GetString($manifest)
    }
    foreach ($line in ($manifest -split "\r?\n")) {
        $trimmed = $line.Trim()
        if ($trimmed -match "^([0-9a-fA-F]{64})$") {
            return $Matches[1].ToLowerInvariant()
        }
        $escapedName = [Regex]::Escape($AssetName)
        if ($trimmed -match "^([0-9a-fA-F]{64})\s+\*?${escapedName}$") {
            return $Matches[1].ToLowerInvariant()
        }
    }
    throw "Could not find a valid 64-char SHA-256 entry for $AssetName in $ManifestUrl"
}

function Assert-FileSha256 {
    param(
        [string]$Path,
        [string]$ExpectedSha256,
        [string]$Label
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "$Label download produced no file at $Path"
    }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $ExpectedSha256) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        throw "SHA-256 mismatch for $Label! Expected $ExpectedSha256, got $actual. Deleted untrusted file."
    }
    Write-Host "Verified SHA-256 for ${Label}: $actual"
}

function Assert-PeExecutable {
    param(
        [string]$Path,
        [int]$MinBytes = 1048576
    )
    $item = Get-Item -LiteralPath $Path
    if ($item.Length -lt $MinBytes) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        throw "Binary $Path is unexpectedly small ($($item.Length) bytes < $MinBytes)."
    }
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $b0 = $fs.ReadByte()
        $b1 = $fs.ReadByte()
    } finally {
        $fs.Dispose()
    }
    if ($b0 -ne 0x4D -or $b1 -ne 0x5A) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        throw "Binary $Path does not have a valid Windows PE 'MZ' header."
    }
}

$root = Split-Path -Parent $PSScriptRoot
$binDir = Join-Path $root "bin"
New-Item -ItemType Directory -Force -Path $binDir | Out-Null

$ytDlpPath = Join-Path $binDir "yt-dlp.exe"
if (-not (Test-Path -LiteralPath $ytDlpPath)) {
    $ytBase = "https://github.com/yt-dlp/yt-dlp/releases/download/$YtDlpVersion"
    $expectedYtHash = Resolve-ExpectedSha256 `
        -PinnedHash $YtDlpSha256 `
        -ManifestUrl "$ytBase/SHA2-256SUMS" `
        -AssetName "yt-dlp.exe"
    $ytTmp = "$ytDlpPath.download"
    Write-Host "Downloading yt-dlp.exe ($YtDlpVersion)..."
    Invoke-WebRequest -Uri "$ytBase/yt-dlp.exe" -OutFile $ytTmp -UseBasicParsing
    Assert-FileSha256 -Path $ytTmp -ExpectedSha256 $expectedYtHash -Label "yt-dlp.exe ($YtDlpVersion)"
    Assert-PeExecutable -Path $ytTmp -MinBytes 5000000
    Move-Item -LiteralPath $ytTmp -Destination $ytDlpPath -Force
} else {
    Write-Host "yt-dlp.exe already present, verifying PE header..."
    Assert-PeExecutable -Path $ytDlpPath -MinBytes 5000000
}

$ffmpegZip = Join-Path $binDir "ffmpeg.zip"
$ffmpegExe = Join-Path $binDir "ffmpeg.exe"
if (-not (Test-Path -LiteralPath $ffmpegExe)) {
    $ffmpegUrl = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip"
    $expectedFfmpegHash = Resolve-ExpectedSha256 `
        -PinnedHash $FfmpegZipSha256 `
        -ManifestUrl "$ffmpegUrl.sha256" `
        -AssetName "ffmpeg-release-essentials.zip"
    Write-Host "Downloading ffmpeg (release essentials)..."
    Invoke-WebRequest -Uri $ffmpegUrl -OutFile $ffmpegZip -UseBasicParsing
    Assert-FileSha256 -Path $ffmpegZip -ExpectedSha256 $expectedFfmpegHash -Label "ffmpeg-release-essentials.zip"
    $extractDir = Join-Path $binDir "_ffmpeg_extract"
    try {
        Expand-Archive -LiteralPath $ffmpegZip -DestinationPath $extractDir -Force
        $exeFound = Get-ChildItem -LiteralPath $extractDir -Recurse -Filter "ffmpeg.exe" | Select-Object -First 1
        if (-not $exeFound) {
            throw "ffmpeg.exe was not found inside verified archive $ffmpegZip"
        }
        Assert-PeExecutable -Path $exeFound.FullName -MinBytes 20000000
        Copy-Item -LiteralPath $exeFound.FullName -Destination $ffmpegExe -Force
    } finally {
        Remove-Item -LiteralPath $ffmpegZip -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "ffmpeg.exe already present, verifying PE header..."
    Assert-PeExecutable -Path $ffmpegExe -MinBytes 20000000
}

Write-Host "Done. Verified binaries in $binDir"
