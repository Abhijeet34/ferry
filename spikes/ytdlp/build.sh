#!/bin/bash
# Fetches the pinned CPython for iOS and the pure-Python wheels, checks their
# SHA-256, and builds YTSpike.app. Everything downloaded or built lives under
# $WORK; the only things written next to this script are two gitignored
# symlinks, Python.xcframework and app_packages, that the Xcode project reads.
#
#   ./build.sh simulator   # Debug build for the arm64 iOS Simulator (the default)
#   ./build.sh device      # unsigned Release build for iphoneos, to measure size
#
# Run it outside the agent sandbox: SwiftPM resolves FerryKit's dependencies.
set -euo pipefail

PY_SUPPORT_TAG=3.14-b14
PY_SUPPORT_SHA256=703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee
PY_SUPPORT_URL="https://github.com/beeware/Python-Apple-support/releases/download/${PY_SUPPORT_TAG}/Python-3.14-iOS-support.b14.tar.gz"
# name sha256 url, one per line
WHEELS="
yt_dlp-2026.10.26-py3-none-any.whl a05c5b5d8562f7e8a62f5334348b406af4930d56d3a65f8021d14af0e22339ae https://files.pythonhosted.org/packages/7f/3d/16ea7d5638cf585991f2c5705e8083688dde633d32d0871f2404e0f4d827/yt_dlp-2026.10.26-py3-none-any.whl
yt_dlp_ejs-0.8.0-py3-none-any.whl 79300e5fca7f937a1eeede11f0456862c1b41107ce1d726871e0207424f4bdb4 https://files.pythonhosted.org/packages/e3/bd/520769863744b669440a924271a6159ddd82ad5ae26b4ac4d4b69e9f8d44/yt_dlp_ejs-0.8.0-py3-none-any.whl
certifi-2026.10.23-py3-none-any.whl e9b54de76e530bb6cf0ccd036787103acb58fd42ba930ea8bf948ddbaa2f61d1 https://files.pythonhosted.org/packages/32/d1/a3652fe2c19134d0d15922177821d863cbd7e842d53a21bbe7e8e3a1b5ac/certifi-2026.10.23-py3-none-any.whl
"

TARGET="${1:-simulator}"
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${FERRY_YTDLP_WORK:-${TMPDIR:-/tmp}/ferry-ytdlp}"
DL="$WORK/downloads"

fetch() { # url sha256 dest
    if [ ! -f "$3" ] || ! echo "$2  $3" | shasum -a 256 -c --status; then
        curl -fsSL --retry 3 -o "$3.part" "$1"
        mv "$3.part" "$3"
    fi
    echo "$2  $3" | shasum -a 256 -c --status || { echo "sha256 mismatch: $3" >&2; exit 1; }
}

mkdir -p "$DL"
fetch "$PY_SUPPORT_URL" "$PY_SUPPORT_SHA256" "$DL/python-support.tar.gz"
rm -rf "$WORK/python-support" "$WORK/app_packages"
mkdir -p "$WORK/python-support" "$WORK/app_packages"
tar xzf "$DL/python-support.tar.gz" -C "$WORK/python-support"

echo "$WHEELS" | while read -r name sha url; do
    [ -n "$name" ] || continue
    fetch "$url" "$sha" "$DL/$name"
    # Pure-Python wheels: unpacking is all pip would do here.
    unzip -qo "$DL/$name" -d "$WORK/app_packages"
done

ln -sfn "$WORK/python-support/Python.xcframework" "$HERE/Python.xcframework"
ln -sfn "$WORK/app_packages" "$HERE/app_packages"

case "$TARGET" in
simulator)
    xcodebuild -project "$HERE/YTSpike.xcodeproj" -scheme YTSpike -configuration Debug \
        -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath "$WORK/derived" build -quiet ARCHS=arm64
    echo "built $WORK/derived/Build/Products/Debug-iphonesimulator/YTSpike.app"
    ;;
device)
    xcodebuild -project "$HERE/YTSpike.xcodeproj" -scheme YTSpike -configuration Release \
        -destination 'generic/platform=iOS' \
        -derivedDataPath "$WORK/derived" build -quiet CODE_SIGNING_ALLOWED=NO \
        EXPANDED_CODE_SIGN_IDENTITY=- # utils.sh signs each extension framework itself
    echo "built $WORK/derived/Build/Products/Release-iphoneos/YTSpike.app"
    ;;
*)
    echo "usage: $0 [simulator|device]" >&2
    exit 64
    ;;
esac
