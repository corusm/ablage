#!/bin/sh
# Example script for Ablage: prepends today's date to every file name.
# Ablage passes the dropped files as arguments. The last line of output is
# shown in the window (a URL is copied to the clipboard automatically).
d=$(date +%Y-%m-%d)
for f in "$@"; do
  mv -n -- "$f" "$(dirname -- "$f")/$d $(basename -- "$f")"
done
echo "Renamed $# file(s)"
