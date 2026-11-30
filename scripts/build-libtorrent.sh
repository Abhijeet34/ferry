#!/bin/bash
# Builds libtorrent-rasterbar plus Ferry's C shim (FerryKit/Torrent/shim) as static libraries
# for iphoneos arm64, iphonesimulator arm64 and macOS arm64, and packs them into
# FerryKit/Vendor/FerryLT.xcframework, which FerryKit's CFerryLT binary target names. The
# framework is built, not committed (45 MB a slice); scripts/check.sh runs this when it is
# missing. Downloads are pinned by SHA-256 and everything else lives under $WORK.
# OpenSSL is built in for HTTPS trackers (PLAN.md Phase 4); libtorrent uses it for its hashes too.
# FERRY_LT_SHIM_ONLY=1 recompiles only the shim against the last full build in $WORK and repacks,
# in seconds rather than minutes.
# Grown from spikes/libtorrent/build.sh (decision 0001), which stays as the spike's record.
set -euo pipefail

LT_VERSION=2.0.15
LT_SHA256=5e2e79129823b7ea48721164c32b5aaf83d3fd733b5502100f6705b29f27bb02
LT_URL="https://github.com/arvidn/libtorrent/releases/download/v${LT_VERSION}/libtorrent-rasterbar-${LT_VERSION}.tar.gz"
BOOST_VERSION=1.92.0
BOOST_SHA256=ea7b982002cc9dfbe59b0b217b206f470dc75f3de0bb2973d844118934d82411
# archives.boost.io is not reachable from the build sandbox; the GitHub release carries the same tarball.
BOOST_URL="https://github.com/boostorg/boost/releases/download/boost-${BOOST_VERSION}/boost-${BOOST_VERSION}-b2-nodocs.tar.xz"
# 3.5 is OpenSSL's long-term support series.
OPENSSL_VERSION=3.5.9
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"
IOS_MIN=26.0
MACOS_MIN=26.0

REPO="$(cd "$(dirname "$0")/.." && pwd)"
SHIM="$REPO/FerryKit/Torrent/shim"
VENDOR="$REPO/FerryKit/Vendor"
WORK="${FERRY_LT_WORK:-${TMPDIR:-/tmp}/ferry-lt}"
DL="$WORK/downloads"
SRC="$WORK/src"
BUILD="$WORK/build"
OUT="$WORK/out"
JOBS="$(getconf _NPROCESSORS_ONLN)"

fetch() { # url sha256 dest
    if [ ! -f "$3" ] || ! echo "$2  $3" | shasum -a 256 -c --status; then
        curl -fsSL --retry 3 -o "$3.part" "$1"
        mv "$3.part" "$3"
    fi
    echo "$2  $3" | shasum -a 256 -c --status || { echo "sha256 mismatch: $3" >&2; exit 1; }
}

LT_SRC="$SRC/libtorrent-rasterbar-${LT_VERSION}"
BOOST_ROOT="$SRC/boost-${BOOST_VERSION}"
OPENSSL_SRC="$SRC/openssl-${OPENSSL_VERSION}"
SHIM_ONLY=${FERRY_LT_SHIM_ONLY:-}
if [ -n "$SHIM_ONLY" ] && [ ! -f "$BUILD/macos/Makefile" ]; then
    echo "FERRY_LT_SHIM_ONLY needs a full build in $WORK first" >&2
    exit 1
fi

if [ -z "$SHIM_ONLY" ]; then
    mkdir -p "$DL"
    fetch "$LT_URL" "$LT_SHA256" "$DL/libtorrent.tar.gz"
    fetch "$BOOST_URL" "$BOOST_SHA256" "$DL/boost.tar.xz"
    fetch "$OPENSSL_URL" "$OPENSSL_SHA256" "$DL/openssl.tar.gz"
    rm -rf "$SRC" "$BUILD" "$OUT"
    mkdir -p "$SRC" "$BUILD" "$OUT"
    tar xzf "$DL/libtorrent.tar.gz" -C "$SRC"
    tar xJf "$DL/boost.tar.xz" -C "$SRC"
    tar xzf "$DL/openssl.tar.gz" -C "$SRC"
fi
rm -rf "$OUT"
mkdir -p "$OUT"

# A wrapper project builds the shim against the exact compile definitions
# libtorrent exports (TORRENT_*, BOOST_ASIO_*), so the shim and the library
# agree on class layouts.
WRAP="$BUILD/wrapper"
mkdir -p "$WRAP"
cat > "$WRAP/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.20)
project(ferrylt CXX)
add_subdirectory("$LT_SRC" libtorrent)
add_library(ferrylt STATIC "$SHIM/ferry_lt.cpp")
target_include_directories(ferrylt PUBLIC "$SHIM")
target_link_libraries(ferrylt PRIVATE torrent-rasterbar)
EOF

HEADERS="$BUILD/headers"
mkdir -p "$HEADERS"
cp "$SHIM/ferry_lt.h" "$HEADERS/"
cat > "$HEADERS/module.modulemap" <<'EOF'
module CFerryLT {
    header "ferry_lt.h"
    link "c++"
    link framework "CoreFoundation"
    link framework "SystemConfiguration"
    export *
}
EOF

build_openssl() { # name openssl_target version_flag
    local dir="$BUILD/openssl-$1" prefix="$BUILD/openssl-$1/install"
    mkdir -p "$dir"
    (cd "$dir" && "$OPENSSL_SRC/Configure" "$2" no-shared no-tests no-apps no-docs no-module \
        --prefix="$prefix" --libdir=lib "$3" >"$dir.configure.log" \
        && make -j "$JOBS" build_libs >"$dir.build.log" && make install_dev >>"$dir.build.log")
}

build_slice() { # name sysroot system_name deployment_target
    local dir="$BUILD/$1" ssl="$BUILD/openssl-$1/install"
    if [ -n "$SHIM_ONLY" ]; then
        cmake --build "$dir" --target ferrylt -j "$JOBS" >"$dir.build.log"
        libtool -static -o "$dir/libFerryLT.a" "$dir/libferrylt.a" "$dir/libtorrent/libtorrent-rasterbar.a" \
            "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a"
        echo "$1: $(stat -f %z "$dir/libFerryLT.a") bytes"
        return
    fi
    case $1 in
        ios) build_openssl ios ios64-xcrun "-mios-version-min=$IOS_MIN" ;;
        ios-sim) build_openssl ios-sim iossimulator-arm64-xcrun "-mios-simulator-version-min=$IOS_MIN" ;;
        macos) build_openssl macos darwin64-arm64 "-mmacosx-version-min=$MACOS_MIN" ;;
    esac
    cmake -S "$WRAP" -B "$dir" -G "Unix Makefiles" \
        -DCMAKE_SYSTEM_NAME="$3" \
        -DCMAKE_OSX_SYSROOT="$2" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$4" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_CXX_STANDARD=17 \
        -DBUILD_SHARED_LIBS=OFF \
        -Dencryption=ON -Ddht=ON -Dgnutls=OFF -Ddeprecated-functions=OFF \
        -DOPENSSL_ROOT_DIR="$ssl" -DOPENSSL_USE_STATIC_LIBS=TRUE \
        -DCMAKE_DISABLE_FIND_PACKAGE_GnuTLS=ON \
        -DCMAKE_DISABLE_FIND_PACKAGE_LibGcrypt=ON \
        -DBoost_INCLUDE_DIR="$BOOST_ROOT" -DBOOST_ROOT="$BOOST_ROOT" \
        -DCMAKE_FIND_ROOT_PATH="$BOOST_ROOT;$ssl" \
        >"$dir.configure.log"
    grep -q "TORRENT_USE_OPENSSL" "$dir/libtorrent/CMakeFiles/torrent-rasterbar.dir/flags.make" \
        || { echo "$1: libtorrent did not find OpenSSL; see $dir.configure.log" >&2; exit 1; }
    cmake --build "$dir" --target ferrylt -j "$JOBS" >"$dir.build.log"
    libtool -static -o "$dir/libFerryLT.a" "$dir/libferrylt.a" "$dir/libtorrent/libtorrent-rasterbar.a" \
        "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a"
    echo "$1: $(stat -f %z "$dir/libFerryLT.a") bytes"
}

START=$(date +%s)
build_slice ios iphoneos iOS "$IOS_MIN"
build_slice ios-sim iphonesimulator iOS "$IOS_MIN"
build_slice macos macosx Darwin "$MACOS_MIN"

xcodebuild -create-xcframework \
    -library "$BUILD/ios/libFerryLT.a" -headers "$HEADERS" \
    -library "$BUILD/ios-sim/libFerryLT.a" -headers "$HEADERS" \
    -library "$BUILD/macos/libFerryLT.a" -headers "$HEADERS" \
    -output "$OUT/FerryLT.xcframework" >/dev/null
# Replaced whole, through a rename, so a failed build never leaves half a framework.
mkdir -p "$VENDOR"
rm -rf "$VENDOR/FerryLT.xcframework.new"
cp -R "$OUT/FerryLT.xcframework" "$VENDOR/FerryLT.xcframework.new"
rm -rf "$VENDOR/FerryLT.xcframework"
mv "$VENDOR/FerryLT.xcframework.new" "$VENDOR/FerryLT.xcframework"
echo "built $VENDOR/FerryLT.xcframework in $(( $(date +%s) - START ))s"
