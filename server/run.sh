#!/bin/sh
# Voice server for Read Aloud (Mac or Linux).  The first run sets it up in
# this folder (about 1 GB on a Mac with Apple silicon, 500 MB elsewhere);
# later runs just start it.  It brings its own Python; nothing is
# installed outside this folder, and it needs no sudo.  Delete the folder to
# remove it all.
# "./run.sh test" measures how fast this computer speaks.
set -e
cd "$(dirname "$0")"

apple=""
if [ "$(uname -s)-$(uname -m)" = Darwin-arm64 ]; then apple=1; fi

# uv (https://docs.astral.sh/uv/) installs Python and the packages.
UV_VERSION=0.14.0
get_uv() {
    [ -x uv/uv ] && [ "$(cat uv/version 2>/dev/null)" = "$UV_VERSION" ] && return
    case "$(uname -s)-$(uname -m)" in
        Darwin-arm64) build=aarch64-apple-darwin sum=9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1 ;;
        Darwin-x86_64) build=x86_64-apple-darwin sum=07fdb9ee2c47f75a690aa112499a47795d16f4d4c6003e1fb039d129a7f75f45 ;;
        Linux-x86_64) build=x86_64-unknown-linux-gnu sum=5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9 ;;
        Linux-aarch64) build=aarch64-unknown-linux-gnu sum=8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef ;;
        *) echo "This script does not know this kind of computer: $(uname -s) $(uname -m)" >&2; exit 1 ;;
    esac
    rm -rf uv && mkdir uv
    curl -fL --progress-bar -o uv/uv.tar.gz \
        "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-$build.tar.gz"
    if command -v sha256sum >/dev/null 2>&1; then got=$(sha256sum uv/uv.tar.gz)
    else got=$(shasum -a 256 uv/uv.tar.gz); fi
    if [ "${got%% *}" != "$sum" ]; then
        echo "The download of uv is damaged. Run this again." >&2; rm -rf uv; exit 1
    fi
    tar xzf uv/uv.tar.gz -C uv --strip-components=1
    rm uv/uv.tar.gz
    echo "$UV_VERSION" > uv/version
}

get() {
    [ -s "models/$1" ] && return
    echo "Downloading $1 ..."
    mkdir -p models
    curl -fL --progress-bar -o "models/$1.part" \
        "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/$1"
    mv "models/$1.part" "models/$1"
}

# Fixed versions, known to work together.  PyTorch above all: 2.16 no longer
# has torch.jit.script, which misaki's packages need.
if [ -n "$apple" ]; then packages="mlx-audio==0.6.13 misaki[en]==0.9.4 torch==2.9.1"; size="1 GB"
else packages="kokoro-onnx==0.6.1"; size="500 MB"; fi
# Small ones apart, so that a new one here does not repeat it all: av packs the
# audio; misaki would fetch the other on the first start, with pip, which uv
# leaves out.
extra="av==19.1.0"
if [ -n "$apple" ]; then extra="$extra https://github.com/explosion/spacy-models/releases/download/en_core_web_sm-3.8.0/en_core_web_sm-3.8.0-py3-none-any.whl"; fi

# All inside this folder.  The cache keeps finished downloads if the set-up is
# interrupted; it goes once all is installed.
export UV_CACHE_DIR="$PWD/uv/cache" UV_PYTHON_INSTALL_DIR="$PWD/uv/python"
export UV_HTTP_TIMEOUT=300 UV_NO_CONFIG=1

# Set up again when an earlier version of this script used other packages.
if [ "$(cat venv/ready 2>/dev/null)" != "$packages" ]; then
    echo "Setting up (only this once). This downloads about $size and can take several"
    echo "minutes. If it is interrupted, just run it again."
    echo
    echo "Step 1 of 3: preparing Python ..."
    get_uv
    rm -rf venv
    uv/uv venv -q --managed-python --python 3.12 venv
    echo "Step 2 of 3: downloading and installing the speech software ..."
    # shellcheck disable=SC2086
    uv/uv pip install --python venv/bin/python $packages
    echo "Step 3 of 3: getting the voice ..."
    echo "$packages" > venv/ready
fi
if [ "$(cat venv/ready-extra 2>/dev/null)" != "$extra" ]; then
    get_uv
    # shellcheck disable=SC2086
    uv/uv pip install --python venv/bin/python $extra
    echo "$extra" > venv/ready-extra
    rm -rf uv/cache
fi

get voices-v1.0.bin
export KOKORO_VOICES=models/voices-v1.0.bin
if [ -n "$apple" ]; then
    export TTS_ENGINE=mlx
else
    get kokoro-v1.0.onnx
    export TTS_ENGINE=onnx KOKORO_MODEL=models/kokoro-v1.0.onnx
fi

if [ "${1:-}" = test ]; then exec venv/bin/python kokoro_server.py --speed-test; fi

port="${TTS_PORT:-8880}"
if [ "$(uname -s)" = Darwin ]; then ip=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)
else ip=$(hostname -I 2>/dev/null | awk '{ print $1 }'); fi
echo
echo "In the plugin, set the voice service to:  ${ip:-<address of this computer>}:$port"
echo "Leave this window open while listening; Ctrl-C stops the server."
echo
echo "Starting (the first time can take a few minutes)."
echo "It is ready when it says \"listening\" ..."
echo
exec venv/bin/python kokoro_server.py
