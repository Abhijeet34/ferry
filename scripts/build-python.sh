#!/bin/bash
# Fetches the pinned CPython for iOS (BeeWare Python-Apple-support) and the pure-Python wheels
# media links need (yt-dlp, its EJS solver scripts, certifi), checks every archive's SHA-256,
# and unpacks them into Vendor/python, which is built, not committed. Ferry's Install Python
# build phase copies them into the app (PLAN.md Phase 4b). scripts/check.sh runs this when
# Vendor/python is missing. Grown from spikes/ytdlp/build.sh (decision 0005).
set -euo pipefail

PY_SUPPORT_TAG=3.14-b14
PY_SUPPORT_SHA256=703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee
PY_SUPPORT_URL="https://github.com/beeware/Python-Apple-support/releases/download/${PY_SUPPORT_TAG}/Python-3.14-iOS-support.b14.tar.gz"
# name sha256 url, one per line. yt-dlp 2026.11.23 pins yt-dlp-ejs 0.8.0 and, in its `pin`
# extra, certifi 2026.10.23.
WHEELS="
yt_dlp-2026.11.23-py3-none-any.whl e9188e0c559905f7ee05acc1ba0b6fb3f310e7565bf6dea5f62b5300e0775e35 https://files.pythonhosted.org/packages/30/1e/f4bf64ca733135e609696c6df77a6c22c6d4909b6e293e4563ae51ea335c/yt_dlp-2026.11.23-py3-none-any.whl
yt_dlp_ejs-0.8.0-py3-none-any.whl 79300e5fca7f937a1eeede11f0456862c1b41107ce1d726871e0207424f4bdb4 https://files.pythonhosted.org/packages/e3/bd/520769863744b669440a924271a6159ddd82ad5ae26b4ac4d4b69e9f8d44/yt_dlp_ejs-0.8.0-py3-none-any.whl
certifi-2026.10.23-py3-none-any.whl e9b54de76e530bb6cf0ccd036787103acb58fd42ba930ea8bf948ddbaa2f61d1 https://files.pythonhosted.org/packages/32/d1/a3652fe2c19134d0d15922177821d863cbd7e842d53a21bbe7e8e3a1b5ac/certifi-2026.10.23-py3-none-any.whl
"

REPO="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$REPO/Vendor/python"
WORK="${FERRY_PY_WORK:-${TMPDIR:-/tmp}/ferry-python}"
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
rm -rf "$VENDOR.part"
mkdir -p "$VENDOR.part/support" "$VENDOR.part/app_packages"
tar xzf "$DL/python-support.tar.gz" -C "$VENDOR.part/support"
echo "$WHEELS" | while read -r name sha url; do
    [ -n "$name" ] || continue
    fetch "$url" "$sha" "$DL/$name"
    # Pure-Python wheels: unpacking is all pip would do here.
    unzip -qo "$DL/$name" -d "$VENDOR.part/app_packages"
done
mv "$VENDOR.part/support/Python.xcframework" "$VENDOR.part/Python.xcframework"
rm -rf "$VENDOR.part/support" "$VENDOR"
mv "$VENDOR.part" "$VENDOR"
echo "built $VENDOR"
