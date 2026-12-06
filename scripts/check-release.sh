#!/bin/sh
# Checks release files for things that must never be published: home folder paths
# (e.g. in a DMG's .DS_Store or a binary), private keys and tokens.
#   scripts/check-release.sh dist/v1.4.0
# Extra patterns (e.g. your own name or hostnames) can be passed in
# ABLAGE_PRIVATE_PATTERNS as an extended regex; they are not stored in the repo.
set -eu
DIR="$1"
WORK="$(mktemp -d)"
trap 'hdiutil detach "$WORK/dmg" -quiet 2>/dev/null || true; rm -rf "$WORK"' EXIT
# (Written in pieces so this file doesn't trip secret scanners itself.)
KEY='PRIV''ATE KEY'; GH='gh''p_'; PAT='github''_pat_'; AWS='AK''IA'
PATTERN="/Users/[A-Za-z]|/home/[a-z][a-z0-9_-]+/|BEGIN [A-Z ]*$KEY|$GH[A-Za-z0-9]{20}|$PAT|$AWS[0-9A-Z]{16}|xox[baprs]-"
[ -n "${ABLAGE_PRIVATE_PATTERNS:-}" ] && PATTERN="$PATTERN|$ABLAGE_PRIVATE_PATTERNS"
fail=0
scan() {  # scan <label> <path>
  hits=$(find "$2" -type f -print0 | xargs -0 strings -a 2>/dev/null | grep -Ei -e "$PATTERN" | sort -u | head -5 || true)
  if [ -n "$hits" ]; then echo "✗ $1:"; echo "$hits" | sed 's/^/    /'; fail=1; else echo "✓ $1"; fi
}
for f in "$DIR"/*; do
  name=$(basename "$f")
  case "$name" in
    *.zip) mkdir "$WORK/zip"; ditto -x -k "$f" "$WORK/zip" 2>/dev/null || unzip -q "$f" -d "$WORK/zip"; scan "$name" "$WORK/zip" ;;
    *.tar.gz) mkdir "$WORK/tar"; tar xzf "$f" -C "$WORK/tar"; scan "$name" "$WORK/tar"
      owners=$(python3 -c 'import sys, tarfile
t = tarfile.open(sys.argv[1])
print(" ".join(sorted({m.uname or str(m.uid) for m in t} | {m.gname or str(m.gid) for m in t})))' "$f")
      case "$owners" in 0|root|"0 root"|"") ;; *) echo "✗ $name: files carry owner names ($owners)"; fail=1 ;; esac ;;
    *.dmg) mkdir "$WORK/dmg"; hdiutil attach "$f" -nobrowse -readonly -mountpoint "$WORK/dmg" -quiet
      scan "$name" "$WORK/dmg"; hdiutil detach "$WORK/dmg" -quiet ;;
    *) scan "$name" "$f" ;;
  esac
done
[ "$fail" = 0 ] && echo "Release files look clean." || { echo "Not publishing: private data found."; exit 1; }
