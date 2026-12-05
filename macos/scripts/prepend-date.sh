#!/bin/zsh
# Example script for Ablage: prefixes every file name with today's date.
# Ablage passes the dropped files as arguments. The last line of output is
# shown in the panel (if it's a URL, it's copied to the clipboard).
d=$(date +%Y-%m-%d)
for f in "$@"; do
  mv -n "$f" "$(dirname "$f")/$d $(basename "$f")"
done
echo "Renamed $# file(s)"
