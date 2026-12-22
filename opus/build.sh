#!/bin/sh
# Build readaloud.koplugin/bin/libopus.so for the Kindle (32-bit ARM, glibc
# 2.19 or later).  Needs Python 3, curl and Linux or macOS.
set -e
cd "$(dirname "$0")" && mkdir -p build && cd build
python3 -m venv v && v/bin/pip install -q ziglang==0.17.1 cmake ninja
curl -sSL -o opus.tgz https://github.com/xiph/opus/releases/download/v1.5.2/opus-1.5.2.tar.gz
echo "65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1  opus.tgz" | shasum -a 256 -c
mkdir -p src && tar xzf opus.tgz -C src --strip-components=1
zig="$PWD/v/bin/python -m ziglang"
printf '#!/bin/sh\nexec %s cc -target arm-linux-gnueabihf.2.19 -mcpu=cortex_a9 -s "$@"\n' "$zig" > cc
printf '#!/bin/sh\nexec %s ar "$@"\n' "$zig" > ar
chmod +x cc ar
v/bin/cmake -G Ninja -S src -B out -DCMAKE_MAKE_PROGRAM="$PWD/v/bin/ninja" \
    -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=armv7-a \
    -DCMAKE_C_COMPILER="$PWD/cc" -DCMAKE_AR="$PWD/ar" -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=ON -DOPUS_BUILD_TESTING=OFF -DOPUS_FIXED_POINT=ON \
    -DOPUS_DISABLE_INTRINSICS=ON -DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,defs
# Without the intrinsics: CMake leaves out the assembly they rely on, and the
# library would not load.  "defs" makes any such gap an error here.
v/bin/ninja -C out
cp -L out/libopus.so ../../readaloud.koplugin/bin/libopus.so
