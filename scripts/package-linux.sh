#!/bin/sh
# Packs the Linux version into <out-dir>/Ablage-Linux.tar.gz (no owner names, no macOS metadata).
#   scripts/package-linux.sh dist/v1.4.0
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$(mkdir -p "${1:-.}" && cd "${1:-.}" && pwd)"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Ablage-Linux"
for f in ablage bin data scripts install.sh README.md requirements.txt; do
  cp -R "$ROOT/linux/$f" "$STAGE/Ablage-Linux/"
done
find "$STAGE" \( -name __pycache__ -o -name '*.pyc' -o -name .DS_Store \) -prune -exec rm -rf {} +
cd "$STAGE"
if tar --version 2>/dev/null | grep -q GNU; then
  tar --owner=0 --group=0 --numeric-owner -czf "$OUT/Ablage-Linux.tar.gz" Ablage-Linux
else  # macOS (bsdtar)
  xattr -cr Ablage-Linux 2>/dev/null || true
  COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata --uid 0 --gid 0 --uname "" --gname "" \
    -czf "$OUT/Ablage-Linux.tar.gz" Ablage-Linux
fi
echo "Release: $OUT/Ablage-Linux.tar.gz"
