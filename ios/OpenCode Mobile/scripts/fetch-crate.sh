#!/bin/bash
# Fetch crate, the VM engine this app runs Linux in, as Frameworks/Crate.xcframework.
#
# It is a pinned release of github.com/oneamendez/crate, checked against its SHA-256, so moving to
# another engine is a commit here. The engine is a static library with its own module map, so the
# app imports it as `CrateEngine` and no bridging header is needed. iOS builds only: this app does
# not run on the Simulator, which cannot make memory executable.
#
#     ./scripts/fetch-crate.sh
set -euo pipefail

VERSION=v0.2.0
SHA256=b6dcd06a87a63de3d16eb6d0f02e70140e0ea26c16b7b19e8f6852fde514c519

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$REPO/Frameworks"
if [ "$(cat "$DEST/Crate.version" 2>/dev/null)" = "$VERSION" ] && [ -d "$DEST/Crate.xcframework" ]; then
    echo "crate $VERSION already in Frameworks/"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
curl --fail --location --silent --show-error --output "$WORK/Crate.xcframework.zip" \
    "https://github.com/oneamendez/crate/releases/download/$VERSION/Crate.xcframework.zip"
echo "$SHA256  $WORK/Crate.xcframework.zip" | shasum -a 256 --check --quiet
mkdir "$WORK/out"
ditto -x -k "$WORK/Crate.xcframework.zip" "$WORK/out"
[ -d "$WORK/out/Crate.xcframework" ] || { echo "no Crate.xcframework in the zip" >&2; exit 1; }
mkdir -p "$DEST"
rm -rf "$DEST/Crate.xcframework"
mv "$WORK/out/Crate.xcframework" "$DEST/"
echo "$VERSION" > "$DEST/Crate.version"
echo "crate $VERSION in Frameworks/"
