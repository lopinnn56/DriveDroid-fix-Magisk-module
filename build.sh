#!/usr/bin/env bash
#
# DriveDroid fix — build the installable Magisk module zip.
#
# Usage:
#   ./build.sh                 # version read from module.prop
#   ./build.sh v1.2.0 120      # override version and versionCode
#
# Output: build/DriveDroid-Fix-<version>.zip
#
# The zip layout is the one Magisk expects:
#   module.prop, customize.sh, service.sh, ...   (module payload at the root)
#   META-INF/com/google/android/update-binary
#   META-INF/com/google/android/updater-script
#

set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
cd "$ROOT"

OUT_DIR=${OUT_DIR:-build}
ZIP_NAME_PREFIX=${ZIP_NAME_PREFIX:-DriveDroid-Fix}

# ------------------------------------------------------------------- versioning

PROP=module.prop
[ -f "$PROP" ] || { echo "module.prop not found" >&2; exit 1; }

prop_get() { sed -n "s/^$1=//p" "$PROP" | head -n1; }

VERSION=${1:-$(prop_get version)}
VERSION_CODE=${2:-$(prop_get versionCode)}

[ -n "$VERSION" ] || { echo "cannot determine version" >&2; exit 1; }
[ -n "$VERSION_CODE" ] || VERSION_CODE=1

echo "==> Building DriveDroid Fix $VERSION (versionCode $VERSION_CODE)"

# ------------------------------------------------------------- sanity: payload

REQUIRED="module.prop customize.sh service.sh META-INF/com/google/android/update-binary META-INF/com/google/android/updater-script"
for f in $REQUIRED; do
  [ -f "$f" ] || { echo "missing required file: $f" >&2; exit 1; }
done

# The module must not ship the config template, the test suite or CI files.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
STAGE="$STAGE/module"
mkdir -p "$STAGE"

copy() { # path...
  for f in "$@"; do
    [ -e "$f" ] || continue
    mkdir -p "$STAGE/$(dirname "$f")"
    cp -a "$f" "$STAGE/$f"
  done
}

copy module.prop customize.sh service.sh uninstall.sh action.sh config.sample LICENSE
copy META-INF/com/google/android/update-binary
copy META-INF/com/google/android/updater-script

# Normalise the version fields in the staged module.prop.
sed -i "s|^version=.*|version=$VERSION|" "$STAGE/module.prop"
sed -i "s|^versionCode=.*|versionCode=$VERSION_CODE|" "$STAGE/module.prop"

# Permissions inside the zip: scripts executable, everything else readable.
find "$STAGE" -type f -name '*.sh' -exec chmod 0755 {} +
chmod 0755 "$STAGE/META-INF/com/google/android/update-binary"
find "$STAGE" -type f ! -name '*.sh' -exec chmod 0644 {} +
chmod 0755 "$STAGE/META-INF/com/google/android/update-binary"

# ------------------------------------------------------------------ package it

mkdir -p "$OUT_DIR"
ZIP="$OUT_DIR/${ZIP_NAME_PREFIX}-${VERSION}.zip"
rm -f "$ZIP"

# -X drops extra attributes, -r recurses; paths are stored relative to the root.
( cd "$STAGE" && zip -qrX "$ROOT/$ZIP" . -x '.*' -x '*/.*' )

echo "==> $(du -h "$ZIP" | cut -f1)  $ZIP"
unzip -l "$ZIP" | sed -n '1,20p'

echo "$ZIP"
