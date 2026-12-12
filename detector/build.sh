#!/bin/bash
# Builds the static i2l-detect binaries shipped in bin/detect/<arch>/.
#
# Needs: git, cmake, ninja (or make), python3 with the "ziglang" package
# (pip install ziglang) - zig is used as a cross compiler with its bundled
# musl libc, so every binary is fully static and has no runtime dependency.
#
# Usage: detector/build.sh [armv7 aarch64 x86_64]

set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
WORK="${WORK:-/tmp/i2l-detector-build}"
NCNN_TAG=20261020
ARCHS="${*:-armv7 aarch64 x86_64}"

mkdir -p "$WORK"
if [ ! -d "$WORK/ncnn" ]; then
  git clone --depth 1 --branch "$NCNN_TAG" https://github.com/Tencent/ncnn.git "$WORK/ncnn"
fi

for ARCH in $ARCHS; do
  case "$ARCH" in
    armv7)   TARGET="arm-linux-musleabihf";  CPU="-mcpu=cortex_a7"; PROC=arm ;;
    aarch64) TARGET="aarch64-linux-musl";    CPU="";                PROC=aarch64 ;;
    x86_64)  TARGET="x86_64-linux-musl";     CPU="-mcpu=x86_64_v2"; PROC=x86_64 ;;
    *) echo "unknown arch $ARCH"; exit 1 ;;
  esac
  B="$WORK/build-$ARCH"
  mkdir -p "$B/tc"
  printf '#!/bin/sh\nexec python3 -m ziglang cc -target %s %s "$@"\n'  "$TARGET" "$CPU" > "$B/tc/cc"
  printf '#!/bin/sh\nexec python3 -m ziglang c++ -target %s %s "$@"\n' "$TARGET" "$CPU" > "$B/tc/cxx"
  printf '#!/bin/sh\nexec python3 -m ziglang ar "$@"\n'     > "$B/tc/ar"
  printf '#!/bin/sh\nexec python3 -m ziglang ranlib "$@"\n' > "$B/tc/ranlib"
  chmod +x "$B/tc/"*
  cat > "$B/tc/toolchain.cmake" <<EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR $PROC)
set(CMAKE_C_COMPILER $B/tc/cc)
set(CMAKE_CXX_COMPILER $B/tc/cxx)
set(CMAKE_AR $B/tc/ar)
set(CMAKE_RANLIB $B/tc/ranlib)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
EOF
  cmake -S "$WORK/ncnn" -B "$B/ncnn" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$B/tc/toolchain.cmake" -DCMAKE_BUILD_TYPE=Release \
    -DNCNN_VULKAN=OFF -DNCNN_OPENMP=OFF -DNCNN_THREADS=ON -DNCNN_SHARED_LIB=OFF \
    -DNCNN_BUILD_TOOLS=OFF -DNCNN_BUILD_EXAMPLES=OFF -DNCNN_BUILD_BENCHMARK=OFF -DNCNN_BUILD_TESTS=OFF \
    -DNCNN_RUNTIME_CPU=OFF -DNCNN_DISABLE_RTTI=ON -DNCNN_DISABLE_EXCEPTION=ON \
    -DNCNN_PIXEL_ROTATE=OFF -DNCNN_PIXEL_AFFINE=OFF -DNCNN_PIXEL_DRAWING=OFF \
    -DNCNN_INSTALL_SDK=OFF > "$B/cmake.log"
  cmake --build "$B/ncnn" -j"$(nproc)" > "$B/build.log"
  OUT="$ROOT/bin/detect/$ARCH"
  mkdir -p "$OUT"
  "$B/tc/cxx" -O2 -static -s -fno-rtti -fno-exceptions \
    -I"$WORK/ncnn/src" -I"$B/ncnn/src" \
    "$HERE/detect.cpp" "$B/ncnn/src/libncnn.a" -o "$OUT/i2l-detect"
  chmod 755 "$OUT/i2l-detect"
  ls -la "$OUT/i2l-detect"
done
