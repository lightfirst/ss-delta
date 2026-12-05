#!/usr/bin/env bash
# Build the ss-delta Android APK (arm64-v8a) with EasyTier online play inside.
#
# One command for what the release workflow's android job does
# (.github/workflows/release.yml, docs/09-android.md, docs/EASYTIER.md):
#   1. cross-compile EasyTier's easytier-ffi for arm64-v8a
#      (tools/build-easytier-ffi.py --android)
#   2. build libss-delta.so with the NDK (CMake, games only; the FFI is
#      copied into bin/ beside it, add_game's EASYTIER_FFI_DIR step)
#   3. lay the libraries out for jniLibs, and build and sign the APK with
#      the frontend's Gradle project (third_party/vita3k/vita3k/game-frontend/android)
#
# Usage:
#   tools/build-android-apk.sh                    release APK into build/android/
#   tools/build-android-apk.sh --debug            debuggable APK (adb logcat, run-as)
#   tools/build-android-apk.sh --no-buildtools    skip the on-device module compiler
#                                                 (the APK then needs a PC's setup)
#   tools/build-android-apk.sh --install          adb install -r when done
#   tools/build-android-apk.sh --version v0.6.1   versionName / versionCode
#
# Environment (in the user's shell; TOOLCHAIN and PATH can be left out, they are
# derived from NDK_HOME):
#   export ANDROID_HOME=/home/onelight/Android/Sdk
#   export NDK_HOME=$ANDROID_HOME/ndk/29.0.14206865
#   export OPENSSL_DIR=/home/onelight/openssl-4.0.1
#   export PKG_CONFIG_ALLOW_CROSS=1
# The NDK must be r27 or newer: the fork's C++ uses std::ranges::to and
# std::ranges::contains, which NDK r26's libc++ does not ship (an r26 build stops
# in vita3k/util/src/string_utils.cpp). The fork and upstream build Android with
# NDK 29.0.14206865: sdkmanager --sdk_root="$ANDROID_HOME" "ndk;29.0.14206865".
# When NDK_HOME names an older NDK and a newer one sits in $ANDROID_HOME/ndk, the
# script switches by itself. The FFI's Rust side links through the NDK's clang
# wrappers (aarch64-linux-android28-clang, the APK's minSdk): stale CC_aarch64_
# linux_android & co. from another NDK are overridden with a note. OPENSSL_DIR is
# passed through untouched, but easytier-ffi needs no OpenSSL (rustls and ring).
#
# Needs: cmake, ninja, a JDK (17+), Python 3.12+, protoc (EasyTier's protobuf types),
# Rust (cargo) with rustup, and the git submodules (the script inits the missing ones).
# The first Gradle run downloads Gradle 9.4.1; the CMake configure downloads FFmpeg.

set -euo pipefail

ABI=arm64-v8a
BUILDTOOLS=1
BUILD_TYPE=Release          # the Gradle build type: Release or Debug
INSTALL=0
VERSION=""
GRADLE_ARGS=(--no-daemon --console=plain)

usage() { sed -n '2,39p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
        case "$1" in
        --debug) BUILD_TYPE=Debug ;;
        --no-buildtools) BUILDTOOLS=0 ;;
        --install) INSTALL=1 ;;
        --version) VERSION="$2"; shift ;;
        --jobs) GRADLE_ARGS+=(--max-workers="$2"); JOBS="$2"; shift ;;
        -h|--help) usage ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
        esac
        shift
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FORK="$ROOT/third_party/vita3k"
RECOMP="$ROOT/third_party/recomp"
OUT="$ROOT/build/android"
GAME_ID=ss-delta
APP_ID=io.github.vitarecomps.ssdelta

say() { printf '\n== %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- environment -----------------------------------------------------------

say "Checking the environment"

[ -d "$ROOT/third_party/vita3k" ] || die "$ROOT does not look like the ss-delta checkout"

: "${NDK_HOME:=${ANDROID_NDK_HOME:-}}"
if [ -z "$NDK_HOME" ] && [ -n "${ANDROID_HOME:-}" ] && [ -d "$ANDROID_HOME/ndk" ]; then
        NDK_HOME="$(ls -1d "$ANDROID_HOME"/ndk/* 2>/dev/null | sort -V | tail -1)"
fi
[ -n "$NDK_HOME" ] || die "no NDK: set NDK_HOME (or ANDROID_NDK_HOME), e.g. \$ANDROID_HOME/ndk/29.0.14206865"
[ -d "$NDK_HOME" ] || die "NDK_HOME=$NDK_HOME does not exist"

ndk_major() {
        sed -n 's/^Pkg\.Revision *= *\([0-9][0-9]*\).*/\1/p' "$1/source.properties" 2>/dev/null ||
                true
}
NDK_MAJOR="$(ndk_major "$NDK_HOME")"
case "$NDK_MAJOR" in '' | *[!0-9]*) NDK_MAJOR=0 ;; esac
if [ "$NDK_MAJOR" -lt 27 ] && [ -n "${ANDROID_HOME:-}" ] && [ -d "$ANDROID_HOME/ndk" ]; then
        best=""
        for d in "$ANDROID_HOME"/ndk/*/; do
                m="$(ndk_major "$d")"
                case "$m" in '' | *[!0-9]*) continue ;; esac
                [ "$m" -ge 27 ] || continue
                if [ -z "$best" ] || [ "$m" -gt "$best_m" ]; then best="${d%/}"; best_m="$m"; fi
        done
        if [ -n "$best" ]; then
                echo "note: NDK_HOME points at NDK r$NDK_MAJOR, whose libc++ has no" >&2
                echo "      std::ranges::to; switching to the newer NDK: $best" >&2
                NDK_HOME="$best"
                NDK_MAJOR="$best_m"
        fi
fi
if [ "$NDK_MAJOR" -lt 27 ]; then
        die "the NDK is r$NDK_MAJOR ($NDK_HOME): too old for this code. The fork's C++ uses
std::ranges::to / std::ranges::contains, which NDK r26's libc++ does not ship (the build
stops in vita3k/util/src/string_utils.cpp). Install the NDK the fork and upstream build
Android with:  sdkmanager --sdk_root=\"\$ANDROID_HOME\" 'ndk;29.0.14206865'
and point NDK_HOME at it: export NDK_HOME=\$ANDROID_HOME/ndk/29.0.14206865"
fi

HOST_TAG="$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m | sed 's/aarch64/arm64/;s/x86_64/x86_64/')"
case "$HOST_TAG" in
        linux-x86_64 | darwin-x86_64 | darwin-arm64) ;;
        *) die "unsupported host: $HOST_TAG" ;;
esac
case "${TOOLCHAIN:-}" in
"$NDK_HOME"/toolchains/llvm/prebuilt/*) ;;
*)
        if [ -n "${TOOLCHAIN:-}" ]; then
                echo "note: TOOLCHAIN=$TOOLCHAIN does not belong to NDK_HOME; using the NDK's own" >&2
        fi
        TOOLCHAIN="$NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG" ;;
esac
SYSROOT="$TOOLCHAIN/sysroot"
[ -d "$SYSROOT" ] || die "$TOOLCHAIN has no sysroot: not an NDK r19+ folder"
STRIP="$TOOLCHAIN/bin/llvm-strip"

# The FFI's Rust side links through the NDK's clang wrappers (API 28, the APK's
# minSdk): derive them from the selected NDK, so a shell that still exports
# another NDK's android21-clang paths cannot poison the link.
RUST_CC="$TOOLCHAIN/bin/aarch64-linux-android28-clang"
[ -x "$RUST_CC" ] || die "the selected NDK has no aarch64-linux-android28-clang: not a usable NDK folder"
for v in CC_aarch64_linux_android CXX_aarch64_linux_android AR_aarch64_linux_android \
        CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER; do
        case "$v" in
        CC_aarch64_linux_android) want="$RUST_CC" ;;
        CXX_aarch64_linux_android) want="$RUST_CC++" ;;
        AR_aarch64_linux_android) want="$TOOLCHAIN/bin/llvm-ar" ;;
        CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER) want="$RUST_CC" ;;
        *) continue ;;
        esac
        if [ "${!v:-}" != "$want" ]; then
                [ -n "${!v:-}" ] &&
                        echo "note: $v was set to another clang wrapper; using $want" >&2
                export "$v=$want"
        fi
done
export PKG_CONFIG_ALLOW_CROSS="${PKG_CONFIG_ALLOW_CROSS:-1}"

for tool in cmake ninja python3 cargo git; do
        command -v "$tool" >/dev/null 2>&1 || die "$tool not found: install it and retry"
done
command -v protoc >/dev/null 2>&1 || die "protoc not found: EasyTier's build generates its protobuf types
with it (Debian/Ubuntu: sudo apt install protobuf-compiler)"
java -version 2>&1 | head -1 | grep -Eq 'version "(1[7-9]|[2-9][0-9])' ||
        die "a JDK 17+ must be on PATH for Gradle (java -version: $(java -version 2>&1 | head -1))"
[ -n "${ANDROID_HOME:-}" ] || die "ANDROID_HOME is not set: Gradle needs the SDK"
[ -d "$ANDROID_HOME" ] || die "ANDROID_HOME=$ANDROID_HOME does not exist"

echo "NDK       $NDK_HOME (r$NDK_MAJOR)"
echo "TOOLCHAIN $TOOLCHAIN"
echo "SDK       $ANDROID_HOME"

# --- submodules ------------------------------------------------------------

say "Checking the submodules"

if [ ! -f "$FORK/CMakeLists.txt" ] || [ ! -d "$FORK/external" ]; then
        say "Initializing the ss-delta submodules (third_party/vita3k)"
        git -C "$ROOT" submodule update --init --recursive third_party/vita3k
fi
if [ ! -d "$FORK/external/sdl/android-project/app/src/main/java" ]; then
        say "Initializing the fork's submodules (external/SDL carries the APK's Java side)"
        git -C "$FORK" submodule update --init --recursive
fi
if [ "$BUILDTOOLS" = 1 ] && [ ! -f "$RECOMP/tools/android-build-tools.py" ]; then
        say "Initializing the kit (third_party/recomp), for the on-device build tools"
        git -C "$ROOT" submodule update --init --recursive third_party/recomp
fi

mkdir -p "$OUT/jniLibs/$ABI"

# --- EasyTier's FFI --------------------------------------------------------

say "Building EasyTier's easytier-ffi for $ABI"

FFI_ARGS=(--android --output "$OUT/easytier-ffi" --abi "$ABI" --ndk "$NDK_HOME")
if [ -n "${JOBS:-}" ]; then FFI_ARGS+=(--jobs "$JOBS"); fi
python3 "$ROOT/tools/build-easytier-ffi.py" "${FFI_ARGS[@]}"
[ -f "$OUT/easytier-ffi/$ABI/libeasytier_ffi.so" ] ||
        die "the FFI build did not produce $OUT/easytier-ffi/$ABI/libeasytier_ffi.so"

# --- the game's library ----------------------------------------------------

say "Building libss-delta.so with the NDK (CMake, games only)"

CMAKE_FLAGS=(
        -G Ninja
        -DCMAKE_TOOLCHAIN_FILE="$NDK_HOME/build/cmake/android.toolchain.cmake"
        -DANDROID_NDK="$NDK_HOME"
        -DANDROID_ABI="$ABI"
        -DANDROID_PLATFORM=28
        -DCMAKE_BUILD_TYPE=RelWithDebInfo
        -DVITA3K_GAMES_ONLY=ON
        -DUSE_DISCORD_RICH_PRESENCE=OFF
        -DEASYTIER_FFI_DIR="$OUT/easytier-ffi"
)
cmake -S "$FORK" -B "$OUT/vita3k" "${CMAKE_FLAGS[@]}"
cmake --build "$OUT/vita3k" --target ss-delta

# --- the APK's jniLibs -----------------------------------------------------

say "Laying out jniLibs (stripped)"

shopt -s nullglob
for lib in "$OUT/vita3k/bin/"*.so; do
        "$STRIP" --strip-debug -o "$OUT/jniLibs/$ABI/$(basename "$lib")" "$lib"
        echo "  $(basename "$lib")"
done
shopt -u nullglob
[ -f "$OUT/jniLibs/$ABI/libss-delta.so" ] || die "no libss-delta.so in $OUT/vita3k/bin"
[ -f "$OUT/jniLibs/$ABI/libeasytier_ffi.so" ] || die "no libeasytier_ffi.so beside libss-delta.so"

# --- the on-device build tools (optional) ----------------------------------

GRADLE_PROPS=(
        -Pgame="$GAME_ID"
        -PapplicationId="$APP_ID"
        -PappName="$GAME_ID"
        -PjniLibsDir="$OUT/jniLibs"
)

if [ "$BUILDTOOLS" = 1 ]; then
        say "Building the on-device build tools (the module compiler in the APK)"
        python3 -I "$RECOMP/tools/android-build-tools.py" "$RECOMP/tools/android-build-tools.json" \
                "$OUT/buildtools" --ndk "$NDK_HOME" --project "$ROOT" --cache "$OUT/downloads"
        GRADLE_PROPS+=(-PbuildToolsDir="$OUT/buildtools")
else
        say "Skipping the on-device build tools (the APK then runs modules built on a PC)"
fi

# --- the APK ---------------------------------------------------------------

if [ -z "$VERSION" ]; then
        VERSION="$(git -C "$ROOT" describe --tags --always 2>/dev/null || echo 0.0.0)"
fi
VERSION="${VERSION#v}"
CODE="$(echo "$VERSION" | sed -nE 's/^([0-9]+)\.([0-9]+)\.([0-9]+)$/\1 \2 \3/p' |
        awk '{ print $1 * 10000 + $2 * 100 + $3 }')"
CODE=${CODE:-1}

say "Building the APK (Gradle, $BUILD_TYPE; the wrapper downloads Gradle 9.4.1 once)"

chmod +x "$FORK/android/gradlew"
GRADLE_PROPS+=(-PversionName="$VERSION" -PversionCode="$CODE")
if [ -n "${ANDROID_KEYSTORE:-}" ]; then
        echo "signing with ANDROID_KEYSTORE ($ANDROID_KEYSTORE)"
else
        echo "no ANDROID_KEYSTORE in the environment: the release APK is signed with the debug key"
fi
bash "$FORK/android/gradlew" -p "$FORK/vita3k/game-frontend/android" \
        "assemble${BUILD_TYPE}" "${GRADLE_ARGS[@]}" "${GRADLE_PROPS[@]}"

GRADLE_TYPE="$(echo "$BUILD_TYPE" | tr '[:upper:]' '[:lower:]')"
APK_SRC="$FORK/vita3k/game-frontend/android/build/outputs/apk/$GRADLE_TYPE/game-frontend-$GRADLE_TYPE.apk"
[ -f "$APK_SRC" ] || die "no APK at $APK_SRC"
APK="$OUT/${GAME_ID}-${VERSION}-android.apk"
cp "$APK_SRC" "$APK"
(cd "$OUT" && sha256sum "$(basename "$APK")" > "$(basename "$APK").sha256")

say "Done"
echo "APK      $APK"
echo "sha256   $OUT/$(basename "$APK").sha256"
echo
echo "Online play on the device (docs/EASYTIER.md):"
echo "  * settings > multiplayer > network = online, room_code = <the host's code>"
echo "  * or in Android/data/$APP_ID/files/ss-delta.ini:"
echo "      network = online"
echo "      room_code = ..."
echo "  * the log is ss-delta/vita3k.log in the same files folder"

if [ "$INSTALL" = 1 ]; then
        ADB="$(command -v adb || echo "$ANDROID_HOME/platform-tools/adb")"
        [ -x "$ADB" ] || die "adb not found"
        say "Installing"
        "$ADB" install -r "$APK"
fi
