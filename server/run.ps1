# Voice server for Read Aloud on Windows; start it with run.bat.
# The first run sets it up in this folder (about 6 GB with an NVIDIA graphics
# card, 500 MB without); later runs just start it.  It brings its own
# Python; nothing is installed outside this folder, and it needs no administrator
# rights.  Delete the folder to remove it all.
param([string]$Mode = "")
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

function Stop-Here($message) {
    Write-Host ""
    Write-Host $message -ForegroundColor Yellow
    exit 1
}

# Runs a program, showing what it prints, and stops when it fails.
function Invoke-Step($program, $arguments, $what) {
    & $program @arguments
    if ($LASTEXITCODE -ne 0) {
        Stop-Here "$what failed; the reason is above. Running this again starts the set-up over."
    }
}

function Get-File($name) {
    if ((Test-Path "models/$name") -and (Get-Item "models/$name").Length -gt 0) { return }
    Write-Host "Downloading $name ..."
    New-Item -ItemType Directory -Force models | Out-Null
    Invoke-Step "curl.exe" @("-fL", "--progress-bar", "-o", "models/$name.part",
        "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/$name") "The download"
    Move-Item -Force "models/$name.part" "models/$name"
}

# uv (https://docs.astral.sh/uv/) installs Python and the packages.
$uvVersion = "0.14.0"
$uvSum = "4599e5fcab7f4eb1c1524c2ead0a95f825971b5d32015cdc22477193b4b7e27f"
$uv = Join-Path $PSScriptRoot "uv/uv.exe"
function Get-Uv {
    if ((Test-Path $uv) -and (Test-Path "uv/version") -and
        (Get-Content "uv/version" -Raw).Trim() -eq $uvVersion) { return }
    if (Test-Path uv) { Remove-Item -Recurse -Force uv }
    New-Item -ItemType Directory uv | Out-Null
    Invoke-Step "curl.exe" @("-fL", "--progress-bar", "-o", "uv/uv.zip",
        "https://github.com/astral-sh/uv/releases/download/$uvVersion/uv-x86_64-pc-windows-msvc.zip") "The download"
    if ((Get-FileHash "uv/uv.zip" -Algorithm SHA256).Hash -ne $uvSum) {
        Remove-Item -Recurse -Force uv
        Stop-Here "The download of uv is damaged. Run this again."
    }
    Expand-Archive "uv/uv.zip" -DestinationPath uv
    Remove-Item "uv/uv.zip"
    Set-Content "uv/version" $uvVersion
}

$nvidia = [bool](Get-Command "nvidia-smi" -ErrorAction SilentlyContinue)
# Fixed versions, known to work together.
if ($nvidia) {
    $torch = "torch==2.9.1"
    $torchFrom = "https://download.pytorch.org/whl/cu126"
    $packages = @("kokoro==0.9.4", "misaki[en]==0.9.4", "transformers==5.27.1", $torch)
    # Small ones apart, so that a new one here does not repeat it all: av packs
    # the audio; misaki would fetch the other on the first start, with pip,
    # which uv leaves out.
    $extra = @("av==19.1.0", "https://github.com/explosion/spacy-models/releases/download/en_core_web_sm-3.8.0/en_core_web_sm-3.8.0-py3-none-any.whl")
    $size = "3 GB"
} else {
    $packages = @("kokoro-onnx==0.6.1")
    $extra = @("av==19.1.0")
    $size = "500 MB"
}

# All inside this folder.  The cache keeps finished downloads if the
# set-up is interrupted; it goes once all is installed.
$env:UV_CACHE_DIR = Join-Path $PSScriptRoot "uv/cache"
$env:UV_PYTHON_INSTALL_DIR = Join-Path $PSScriptRoot "uv/python"
$env:UV_HTTP_TIMEOUT = "300"
$env:UV_NO_CONFIG = "1"

$python = Join-Path $PSScriptRoot "venv/Scripts/python.exe"
$install = @("pip", "install", "--python", $python)
$wanted = ($packages -join " ") + $(if ($nvidia) { " cu126" } else { "" })
$have = if (Test-Path "venv/ready") { (Get-Content "venv/ready" -Raw).Trim() } else { "" }
if ($have -ne $wanted) {
    if ($nvidia) { Write-Host "NVIDIA graphics card found; it will do the work." }
    else { Write-Host "No NVIDIA graphics card found; the processor will do the work." }
    Write-Host "Setting up (only this once). This downloads about $size and can take a while."
    Write-Host "If it is interrupted, just run it again."
    Write-Host ""
    Write-Host "Step 1 of 3: preparing Python ..."
    Get-Uv
    if (Test-Path venv) { Remove-Item -Recurse -Force venv }
    Invoke-Step $uv @("venv", "-q", "--managed-python", "--python", "3.12", "venv") "Preparing Python"
    Write-Host "Step 2 of 3: downloading and installing the speech software ..."
    if ($nvidia) {
        Write-Host "First PyTorch, which is most of the download ..."
        Invoke-Step $uv ($install + @($torch, "--index-url", $torchFrom)) "Installing PyTorch"
    }
    Invoke-Step $uv ($install + $packages) "Installing the speech software"
    Write-Host "Step 3 of 3: getting the voice ..."
    Set-Content "venv/ready" $wanted
}
$have = if (Test-Path "venv/ready-extra") { (Get-Content "venv/ready-extra" -Raw).Trim() } else { "" }
if ($have -ne ($extra -join " ")) {
    Get-Uv
    Invoke-Step $uv ($install + $extra) "Installing the speech software"
    Set-Content "venv/ready-extra" ($extra -join " ")
    if (Test-Path "uv/cache") { Remove-Item -Recurse -Force "uv/cache" }
}

Get-File "voices-v1.0.bin"
$env:KOKORO_VOICES = "models/voices-v1.0.bin"
if ($nvidia) {
    $env:TTS_ENGINE = "torch"
} else {
    Get-File "kokoro-v1.0.onnx"
    $env:TTS_ENGINE = "onnx"
    $env:KOKORO_MODEL = "models/kokoro-v1.0.onnx"
}
$env:PYTHONUTF8 = "1"
$env:PYTHONWARNINGS = "ignore" # only advice for the makers of the packages
$env:HF_HUB_DISABLE_SYMLINKS_WARNING = "1"

if ($Mode -eq "test") {
    & $python kokoro_server.py --speed-test
    exit $LASTEXITCODE
}

$port = if ($env:TTS_PORT) { $env:TTS_PORT } else { "8880" }
$ip = "<address of this computer>"
try {
    $net = Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq "Up" } | Select-Object -First 1
    if ($net) { $ip = @($net.IPv4Address)[0].IPAddress }
} catch { }
Write-Host ""
Write-Host "In the plugin, set the voice service to:  ${ip}:$port"
Write-Host "Leave this window open while listening; Ctrl-C stops the server."
Write-Host ""
Write-Host "Starting (the first time can take a few minutes). If Windows asks about"
Write-Host "network access for Python, allow it on private networks."
Write-Host "It is ready when it says `"listening`" ..."
Write-Host ""
& $python kokoro_server.py
exit $LASTEXITCODE
