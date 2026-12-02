[CmdletBinding()]
param(
    [switch]$ForceRedownload
)

$ErrorActionPreference = "Stop"

$protoRoot = Split-Path -Parent $PSScriptRoot
$binDir = Join-Path $protoRoot "bin"
$modelsDir = Join-Path $protoRoot "models"
New-Item -ItemType Directory -Force -Path $binDir | Out-Null
New-Item -ItemType Directory -Force -Path $modelsDir | Out-Null

$ytDlpPath = Join-Path $binDir "yt-dlp.exe"
$ffmpegPath = Join-Path $binDir "ffmpeg.exe"
$ffprobePath = Join-Path $binDir "ffprobe.exe"
$whisperCliPath = Join-Path $binDir "whisper-cli.exe"
$whisperBlasMarker = Join-Path $binDir ".whisper-blas-b5907"
$whisperModelPath = Join-Path $modelsDir "ggml-large-v3-turbo-q5_0.bin"
$vadModelPath = Join-Path $modelsDir "ggml-silero-v6.2.0.bin"
$nodePath = "C:\Program Files\nodejs\node.exe"

if (-not (Test-Path $nodePath)) {
    throw "Expected Node.js executable at $nodePath, but it was not found."
}

$nodeVersionRaw = (& $nodePath --version).Trim()
Write-Host "Node.js verified: $nodePath ($nodeVersionRaw)"

if ($ForceRedownload -or -not (Test-Path $ytDlpPath)) {
    Write-Host "Downloading official standalone yt-dlp.exe..."
    & curl.exe -fSL "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe" -o $ytDlpPath
    if ($LASTEXITCODE -ne 0) {
        throw "curl.exe failed to download yt-dlp.exe (exit code $LASTEXITCODE)."
    }

    $sumsFile = Join-Path $env:TEMP "yt-dlp-SHA2-256SUMS"
    & curl.exe -fSL "https://github.com/yt-dlp/yt-dlp/releases/latest/download/SHA2-256SUMS" -o $sumsFile
    if ($LASTEXITCODE -ne 0) {
        throw "curl.exe failed to download SHA2-256SUMS (exit code $LASTEXITCODE)."
    }

    $expectedLine = Get-Content $sumsFile | Where-Object { $_ -match "\syt-dlp\.exe$" } | Select-Object -First 1
    if (-not $expectedLine) {
        throw "Could not find yt-dlp.exe entry in SHA2-256SUMS."
    }
    $expectedHash = ($expectedLine -split "\s+")[0].ToUpperInvariant()
    $actualHash = (Get-FileHash -Path $ytDlpPath -Algorithm SHA256).Hash.ToUpperInvariant()
    Remove-Item $sumsFile -ErrorAction SilentlyContinue

    if ($actualHash -ne $expectedHash) {
        Remove-Item $ytDlpPath -ErrorAction SilentlyContinue
        throw "SHA-256 mismatch for yt-dlp.exe! Expected: $expectedHash, Actual: $actualHash"
    }
    Write-Host "Verified yt-dlp.exe SHA-256: $actualHash"
} else {
    Write-Host "yt-dlp.exe already present at $ytDlpPath"
}

if ($ForceRedownload -or -not (Test-Path $ffmpegPath) -or -not (Test-Path $ffprobePath)) {
    $ffmpegUrl = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n9.0-latest-win64-lgpl-shared-9.0.zip"
    $zipPath = Join-Path $env:TEMP "ffmpeg-win64-lgpl.zip"
    $extractDir = Join-Path $env:TEMP "ffmpeg-win64-extract"

    Write-Host "Downloading LGPL FFmpeg build: $ffmpegUrl"
    & curl.exe -fSL $ffmpegUrl -o $zipPath
    if ($LASTEXITCODE -ne 0) {
        throw "curl.exe failed to download FFmpeg archive (exit code $LASTEXITCODE)."
    }

    if (Test-Path $extractDir) {
        Remove-Item -Recurse -Force $extractDir
    }
    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

    $extractedBin = Get-ChildItem -Path $extractDir -Directory | Select-Object -First 1
    $binSource = Join-Path $extractedBin.FullName "bin"
    if (-not (Test-Path $binSource)) {
        throw "Expected bin/ folder inside extracted FFmpeg archive at $binSource."
    }

    Copy-Item -Path (Join-Path $binSource "*") -Destination $binDir -Force
    Remove-Item -Force $zipPath -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $extractDir -ErrorAction SilentlyContinue
    Write-Host "Extracted FFmpeg LGPL shared binaries to $binDir"
} else {
    Write-Host "FFmpeg and FFprobe already present in $binDir"
}

if ($ForceRedownload -or -not (Test-Path $whisperCliPath) -or -not (Test-Path $whisperBlasMarker)) {
    $whisperUrl = "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-blas-bin-x64.zip"
    $whisperZip = Join-Path $env:TEMP "whisper-blas-bin-x64.zip"
    $whisperExtractDir = Join-Path $env:TEMP "whisper-win64-extract"

    Write-Host "Downloading whisper.cpp Windows x64 (OpenBLAS) binaries: $whisperUrl"
    & curl.exe -fSL $whisperUrl -o $whisperZip
    if ($LASTEXITCODE -ne 0) {
        throw "curl.exe failed to download whisper-blas-bin-x64.zip (exit code $LASTEXITCODE)."
    }

    if (Test-Path $whisperExtractDir) {
        Remove-Item -Recurse -Force $whisperExtractDir
    }
    Expand-Archive -Path $whisperZip -DestinationPath $whisperExtractDir -Force

    $foundWhisperExe = Get-ChildItem -Path $whisperExtractDir -Filter "whisper-cli.exe" -Recurse -File | Select-Object -First 1
    if (-not $foundWhisperExe) {
        throw "Could not find whisper-cli.exe inside extracted whisper-blas-bin-x64.zip."
    }

    $whisperBinSource = $foundWhisperExe.DirectoryName
    Copy-Item -Path $foundWhisperExe.FullName -Destination $whisperCliPath -Force
    Get-ChildItem -Path $whisperBinSource -Filter "*.dll" -File | ForEach-Object {
        Copy-Item -Path $_.FullName -Destination (Join-Path $binDir $_.Name) -Force
    }
    Set-Content -Path $whisperBlasMarker -Value "b5907-blas" -NoNewline

    Remove-Item -Force $whisperZip -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $whisperExtractDir -ErrorAction SilentlyContinue
    Write-Host "Extracted OpenBLAS whisper-cli.exe and runtime DLLs to $binDir"
} else {
    Write-Host "OpenBLAS whisper-cli.exe already present at $whisperCliPath"
}

if ($ForceRedownload -or -not (Test-Path $whisperModelPath)) {
    $whisperModelUrl = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"
    $whisperModelTmp = "$whisperModelPath.tmp"
    Remove-Item -Force $whisperModelTmp -ErrorAction SilentlyContinue

    Write-Host "Downloading Whisper model ggml-large-v3-turbo-q5_0.bin (~574 MB)..."
    & curl.exe -fSL $whisperModelUrl -o $whisperModelTmp
    if ($LASTEXITCODE -ne 0) {
        Remove-Item -Force $whisperModelTmp -ErrorAction SilentlyContinue
        throw "curl.exe failed to download ggml-large-v3-turbo-q5_0.bin (exit code $LASTEXITCODE)."
    }

    $modelLen = (Get-Item $whisperModelTmp).Length
    if ($modelLen -lt 450MB) {
        Remove-Item -Force $whisperModelTmp -ErrorAction SilentlyContinue
        throw "Downloaded ggml-large-v3-turbo-q5_0.bin appears truncated ($modelLen bytes)."
    }

    Move-Item -Path $whisperModelTmp -Destination $whisperModelPath -Force
    Write-Host "Verified ggml-large-v3-turbo-q5_0.bin ($modelLen bytes) at $whisperModelPath"
} else {
    Write-Host "Whisper model already present at $whisperModelPath"
}

if ($ForceRedownload -or -not (Test-Path $vadModelPath)) {
    $vadModelUrl = "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin"
    $vadModelTmp = "$vadModelPath.tmp"
    Remove-Item -Force $vadModelTmp -ErrorAction SilentlyContinue

    Write-Host "Downloading Silero VAD model ggml-silero-v6.2.0.bin..."
    & curl.exe -fSL $vadModelUrl -o $vadModelTmp
    if ($LASTEXITCODE -ne 0) {
        Remove-Item -Force $vadModelTmp -ErrorAction SilentlyContinue
        throw "curl.exe failed to download ggml-silero-v6.2.0.bin (exit code $LASTEXITCODE)."
    }

    $vadLen = (Get-Item $vadModelTmp).Length
    if ($vadLen -lt 500KB) {
        Remove-Item -Force $vadModelTmp -ErrorAction SilentlyContinue
        throw "Downloaded ggml-silero-v6.2.0.bin appears truncated ($vadLen bytes)."
    }

    Move-Item -Path $vadModelTmp -Destination $vadModelPath -Force
    Write-Host "Verified ggml-silero-v6.2.0.bin ($vadLen bytes) at $vadModelPath"
} else {
    Write-Host "Silero VAD model already present at $vadModelPath"
}

# Verify yt-dlp.exe works with Python removed from PATH (no global Python dependency)
$originalPath = $env:Path
try {
    $filteredPathParts = ($env:Path -split ";") | Where-Object { $_ -and ($_ -notmatch "Python") }
    $env:Path = ($filteredPathParts -join ";")

    Write-Host "`n--- Verification (Python stripped from PATH) ---"
    $ytVersion = (& $ytDlpPath --version).Trim()
    $ffVersionLine = (& $ffmpegPath -version | Select-Object -First 1).Trim()
    $fpVersionLine = (& $ffprobePath -version | Select-Object -First 1).Trim()
    $prevErrPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $null = & $whisperCliPath --version 2>&1
    } finally {
        $ErrorActionPreference = $prevErrPref
    }
    if ($LASTEXITCODE -ne 0) {
        throw "whisper-cli.exe --version exited with code $LASTEXITCODE."
    }
    $whisperModelSizeMB = [Math]::Round((Get-Item $whisperModelPath).Length / 1MB, 1)
    $vadModelSizeKB = [Math]::Round((Get-Item $vadModelPath).Length / 1KB, 1)
    Write-Host "yt-dlp.exe version : $ytVersion"
    Write-Host "ffmpeg.exe         : $ffVersionLine"
    Write-Host "ffprobe.exe        : $fpVersionLine"
    Write-Host "node.exe           : $nodeVersionRaw"
    Write-Host "whisper-cli.exe    : $whisperCliPath (OK)"
    Write-Host "whisper model      : $whisperModelPath ($whisperModelSizeMB MB)"
    Write-Host "silero vad model   : $vadModelPath ($vadModelSizeKB KB)"
} finally {
    $env:Path = $originalPath
}
