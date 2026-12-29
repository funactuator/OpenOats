#!/usr/bin/env bash
# Builds Google's echo canceller (WebRTC AEC3, BSD-3-Clause) into OpenOats/Vendor/webrtc-aec3, from the freedesktop.org
# release of WebRTC's audio processing module (the one PulseAudio and PipeWire use), as one dylib with a small C face.
# Does nothing when it is there. Needs python3 and network the first time; meson and ninja go in a folder of their own.
set -euo pipefail

cd "$(dirname "$0")/.."
SHIM="$(pwd)/scripts/aec3/aec3_shim.cc"
OUT="$(pwd)/OpenOats/Vendor/webrtc-aec3"
NAME=webrtc-audio-processing-2.1
SHA=ae9302824b2038d394f10213cab05312c564a038434269f11dbf68f511f9f9fe

[[ -f "$OUT/liboats-aec3.dylib" ]] && exit 0
mkdir -p "$OUT"
cd "$OUT"
if [[ ! -x tools/bin/meson || ! -x tools/bin/ninja ]]; then
  python3 -m venv tools
  tools/bin/pip install --quiet --disable-pip-version-check meson==1.9.1 ninja==1.13.0
fi
[[ -f "$NAME.tar.xz" ]] || curl -sSLf -o "$NAME.tar.xz" "https://freedesktop.org/software/pulseaudio/webrtc-audio-processing/$NAME.tar.xz"
echo "$SHA  $NAME.tar.xz" | shasum -a 256 -c - >/dev/null
[[ -d "$NAME" ]] || tar xf "$NAME.tar.xz"
# Fetched here because some Pythons have no certificates; meson checks both against the hashes in the release.
CACHE="$NAME/subprojects/packagecache"
mkdir -p "$CACHE"
[[ -f "$CACHE/abseil-cpp-20240722.0.tar.gz" ]] || curl -sSLf -o "$CACHE/abseil-cpp-20240722.0.tar.gz" \
  https://github.com/abseil/abseil-cpp/releases/download/20240722.0/abseil-cpp-20240722.0.tar.gz
[[ -f "$CACHE/abseil-cpp_20240722.0-3_patch.zip" ]] || curl -sSLf -o "$CACHE/abseil-cpp_20240722.0-3_patch.zip" \
  https://wrapdb.mesonbuild.com/v2/abseil-cpp_20240722.0-3/get_patch

export PATH="$OUT/tools/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.2
# Abseil comes from the release's own pinned (and hashed) copy, never from Homebrew: newer ones break the build, and the
# app can't count on them being installed.
[[ -f build/build.ninja ]] || meson setup build "$NAME" --buildtype=release --default-library=static \
  --wrap-mode=forcefallback -Dneon=enabled -Dcpp_args=-fvisibility=hidden
ninja -C build webrtc/modules/audio_processing/libwebrtc-audio-processing-2.a

ABSL="$(cd "$NAME"/subprojects/abseil-cpp-*/ && pwd)"
LIBS=()
while IFS= read -r lib; do LIBS+=("$lib"); done < <(find build -name '*.a')
clang++ -std=c++17 -O2 -arch arm64 -dynamiclib -fvisibility=hidden -fvisibility-inlines-hidden \
  -DWEBRTC_MAC -DWEBRTC_POSIX -DWEBRTC_LIBRARY_IMPL -DWEBRTC_ARCH_ARM64 -DWEBRTC_HAS_NEON -DNDEBUG \
  -I "$NAME/webrtc" -I "$ABSL" "$SHIM" "${LIBS[@]}" -framework CoreFoundation -framework Foundation \
  -Wl,-dead_strip -Wl,-exported_symbol,_oats_aec3_new -Wl,-exported_symbol,_oats_aec3_free \
  -Wl,-exported_symbol,_oats_aec3_process -install_name @rpath/liboats-aec3.dylib -o liboats-aec3.partial.dylib
cp "$NAME/COPYING" WebRTC-LICENSE
cp "$NAME/webrtc/PATENTS" WebRTC-PATENTS 2>/dev/null || true
cp "$ABSL/LICENSE" abseil-LICENSE
mv liboats-aec3.partial.dylib liboats-aec3.dylib
