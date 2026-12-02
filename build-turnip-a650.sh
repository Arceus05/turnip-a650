#!/usr/bin/env bash
# Build Mesa Turnip (freedreno Vulkan) for Black Shark 4S (SD870 / Adreno 650)
# and package it as a driver zip (libvulkan_freedreno.so + meta.json).
#
# Run on x86_64 Linux (Ubuntu 22.04/24.04, WSL2, or GitHub Actions).
#   chmod +x build-turnip-a650.sh && ./build-turnip-a650.sh
#
# Optional env vars:
#   MESA_REF=main        branch / tag / commit (try a tag like mesa-25.3.0 if main breaks)
#   NDK_VER=r27c         Android NDK version
#   ANDROID_API=30       min Android API (phone is Android 12)
#   LTO=1                enable thin-LTO (slower build, can be a bit faster at runtime)
#   PKG_NAME="..."       name shown in the emulator's driver list
set -euo pipefail

MESA_REPO="${MESA_REPO:-https://gitlab.freedesktop.org/mesa/mesa.git}"
MESA_REF="${MESA_REF:-main}"
NDK_VER="${NDK_VER:-r27c}"
ANDROID_API="${ANDROID_API:-30}"
LTO="${LTO:-0}"
PKG_NAME="${PKG_NAME:-Turnip A650 SD870 custom}"
WORK="${WORK:-$PWD/work}"
OUT="${OUT:-$PWD/out}"

mkdir -p "$WORK" "$OUT"

echo "==> Host dependencies"
if command -v apt-get >/dev/null; then
  sudo apt-get update -y
  sudo apt-get install -y git curl unzip zip ninja-build pkg-config \
    python3 python3-pip python3-venv \
    glslang-tools bison flex cmake
fi

# Ubuntu's apt Meson is too old for Mesa main (needs >= 1.7.0), so use a venv.
echo "==> Python venv with new Meson"
python3 -m venv "$WORK/venv"
# shellcheck disable=SC1091
source "$WORK/venv/bin/activate"
pip install --upgrade pip
pip install "meson>=1.7.0" mako pyyaml ply packaging
meson --version

echo "==> Android NDK $NDK_VER"
NDK="$WORK/android-ndk-$NDK_VER"
if [ ! -d "$NDK" ]; then
  curl -L -o "$WORK/ndk.zip" "https://dl.google.com/android/repository/android-ndk-$NDK_VER-linux.zip"
  unzip -q "$WORK/ndk.zip" -d "$WORK"
fi
BIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin"

echo "==> Mesa source ($MESA_REF)"
SRC="$WORK/mesa"
if [ ! -d "$SRC/.git" ]; then
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$MESA_REPO"
fi
git -C "$SRC" fetch --depth 1 origin "$MESA_REF"
git -C "$SRC" checkout -q -f FETCH_HEAD

# Snapdragon 870 = Kryo 585 (Cortex-A77 + A55): ARMv8.2-A with fp16 + dotprod.
# Tuned for A77 but safe on the A55 little cores too.
CPU_FLAGS="-march=armv8.2-a+fp16+dotprod -mtune=cortex-a77"

# NDK clang treats C++ narrowing as an error; Mesa main only builds cleanly with GCC-style leniency.
echo "==> Cross file"
cat > "$WORK/android-aarch64.txt" <<EOF
[binaries]
ar = '$BIN/llvm-ar'
c = ['$BIN/aarch64-linux-android${ANDROID_API}-clang']
cpp = ['$BIN/aarch64-linux-android${ANDROID_API}-clang++', '-static-libstdc++']
c_ld = 'lld'
cpp_ld = 'lld'
strip = '$BIN/llvm-strip'
pkg-config = '/bin/false'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'

[built-in options]
c_args = ['-O3', '-fno-semantic-interposition', '$(echo $CPU_FLAGS | sed "s/ /', '/g")']
cpp_args = ['-O3', '-fno-semantic-interposition', '-Wno-c++11-narrowing', '$(echo $CPU_FLAGS | sed "s/ /', '/g")']
EOF

echo "==> Configure"
rm -rf "$SRC/build"
LTO_OPT="false"; [ "$LTO" = "1" ] && LTO_OPT="true"
meson setup "$SRC/build" "$SRC" \
  --cross-file "$WORK/android-aarch64.txt" \
  -Dbuildtype=release \
  -Db_ndebug=true \
  -Db_lto="$LTO_OPT" \
  -Dstrip=true \
  -Dplatforms=android \
  -Dplatform-sdk-version="$ANDROID_API" \
  -Dandroid-stub=true \
  -Dandroid-libbacktrace=disabled \
  -Dgallium-drivers= \
  -Dvulkan-drivers=freedreno \
  -Dfreedreno-kmds=kgsl \
  -Dvulkan-layers= \
  -Dllvm=disabled \
  -Dglx=disabled -Degl=disabled -Dgbm=disabled \
  -Dgles1=disabled -Dgles2=disabled -Dopengl=false \
  -Dxlib-lease=disabled -Dvalgrind=disabled -Dlibunwind=disabled

echo "==> Compile"
ninja -C "$SRC/build" src/freedreno/vulkan/libvulkan_freedreno.so

echo "==> Package"
PKG="$WORK/pkg"
rm -rf "$PKG"; mkdir -p "$PKG"
cp "$SRC/build/src/freedreno/vulkan/libvulkan_freedreno.so" "$PKG/"
"$BIN/llvm-strip" "$PKG/libvulkan_freedreno.so" || true

HV="$(grep -oP 'VK_HEADER_VERSION</name>\s*\K[0-9]+' "$SRC/src/vulkan/registry/vk.xml" 2>/dev/null | head -1 || true)"
DRV="Vulkan 1.4.${HV:-x}"
[ -z "$HV" ] && DRV="Mesa $(cat "$SRC/VERSION")"

cat > "$PKG/meta.json" <<EOF
{
  "schemaVersion": 1,
  "name": "$PKG_NAME",
  "description": "Turnip built for Adreno 650 (SD870), -O3 tuned for Cortex-A77, GMEM+UBWC default",
  "author": "custom build",
  "packageVersion": "1",
  "vendor": "Mesa",
  "driverVersion": "$DRV",
  "minApi": $ANDROID_API,
  "libraryName": "libvulkan_freedreno.so"
}
EOF

ZIP="$OUT/turnip-a650-$(git -C "$SRC" rev-parse --short HEAD).zip"
(cd "$PKG" && zip -q -9 "$ZIP" libvulkan_freedreno.so meta.json)
echo "==> Done: $ZIP"
