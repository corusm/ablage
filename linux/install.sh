#!/bin/sh
# Install Ablage for Linux (current user only, no sudo needed).
#
#   ./install.sh                  install
#   ./install.sh --autostart      … and start in the background at login
#   ./install.sh --gnome-shortcut … and bind Ctrl+Alt+D to "ablage --toggle" on GNOME
#   ./install.sh --uninstall      remove again (settings are kept)
set -eu

SRC="$(cd "$(dirname "$0")" && pwd)"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
CONF="${XDG_CONFIG_HOME:-$HOME/.config}"
DEST="$DATA/ablage"
BIN="$HOME/.local/bin"
APPS="$DATA/applications"
ICONS="$DATA/icons/hicolor"
AUTOSTART="$CONF/autostart"

AUTO=0; SHORTCUT=0; UNINSTALL=0
for a in "$@"; do
  case "$a" in
    --autostart) AUTO=1 ;;
    --gnome-shortcut) SHORTCUT=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "Unknown option: $a" >&2; exit 2 ;;
  esac
done

if [ "$UNINSTALL" = 1 ]; then
  command -v ablage >/dev/null 2>&1 && ablage --quit >/dev/null 2>&1 || true
  rm -rf "$DEST"
  rm -f "$BIN/ablage" "$APPS/ablage.desktop" "$AUTOSTART/ablage.desktop" \
        "$ICONS/scalable/apps/ablage.svg" "$ICONS/symbolic/apps/ablage-symbolic.svg" \
        "$ICONS/symbolic/apps/ablage-full-symbolic.svg"
  command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$APPS" 2>/dev/null || true
  echo "Ablage removed. Settings are still in $CONF/ablage/ (delete them yourself if you like)."
  echo "Please remove any keyboard shortcut you set up in your system settings."
  exit 0
fi

# --- Check dependencies -----------------------------------------------------
missing=""
python3 -c 'import gi; gi.require_version("Gtk", "3.0"); from gi.repository import Gtk' 2>/dev/null || missing="$missing gtk"
python3 -c 'import PIL' 2>/dev/null || missing="$missing pillow"
python3 -c 'import gi; gi.require_foreign("cairo")' 2>/dev/null || missing="$missing pycairo"
python3 - <<'EOF' 2>/dev/null || missing="$missing appindicator"
import gi
for n in ("AyatanaAppIndicator3", "AppIndicator3"):
    try:
        gi.require_version(n, "0.1"); __import__("gi.repository." + n); break
    except Exception:
        pass
else:
    raise SystemExit(1)
EOF

if [ -n "$missing" ]; then
  echo "Some packages are missing:$missing"
  echo
  if command -v apt >/dev/null 2>&1; then
    echo "  sudo apt install python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 python3-pil"
  elif command -v dnf >/dev/null 2>&1; then
    echo "  sudo dnf install python3-gobject python3-cairo gtk3 libappindicator-gtk3 python3-pillow"
  elif command -v pacman >/dev/null 2>&1; then
    echo "  sudo pacman -S python-gobject python-cairo gtk3 libayatana-appindicator python-pillow"
  elif command -v zypper >/dev/null 2>&1; then
    echo "  sudo zypper install python3-gobject-Gdk python3-gobject-cairo typelib-1_0-Gtk-3_0 typelib-1_0-AyatanaAppIndicator3-0_1 python3-Pillow"
  else
    echo "  Install PyGObject (with cairo support) + GTK 3, (Ayatana)AppIndicator3 and Pillow with your package manager."
  fi
  echo
  case "$missing" in
    *gtk*) echo "Ablage needs GTK – please install the packages first."; exit 1 ;;
  esac
  echo "Installing anyway (without AppIndicator you get a basic tray icon; without Pillow, Shrink Images and image conversion won't work; without pycairo, tiles use plain icons)."
  echo
fi

# ffmpeg is optional: only needed for video/audio in the Convert tile.
if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "Optional: install ffmpeg to convert video and audio with the Convert tile:"
  if command -v apt >/dev/null 2>&1; then echo "  sudo apt install ffmpeg"
  elif command -v dnf >/dev/null 2>&1; then echo "  sudo dnf install ffmpeg   (from RPM Fusion; or ffmpeg-free)"
  elif command -v pacman >/dev/null 2>&1; then echo "  sudo pacman -S ffmpeg"
  elif command -v zypper >/dev/null 2>&1; then echo "  sudo zypper install ffmpeg"
  else echo "  ffmpeg from your package manager"; fi
  echo
fi

# --- Copy files ---------------------------------------------------------------
mkdir -p "$DEST" "$BIN" "$APPS" "$ICONS/scalable/apps" "$ICONS/symbolic/apps"
rm -rf "$DEST/ablage" "$DEST/data"
cp -R "$SRC/ablage" "$DEST/ablage"
mkdir -p "$DEST/data"; cp -R "$SRC/data/icons" "$DEST/data/icons"
mkdir -p "$DEST/scripts"; cp -R "$SRC/scripts/." "$DEST/scripts/"
find "$DEST" -name '__pycache__' -type d -prune -exec rm -rf {} +

cp "$SRC/bin/ablage" "$BIN/ablage"
chmod +x "$BIN/ablage"
# Absolute path, because ~/.local/bin isn't always on PATH for the app menu.
sed "s|^Exec=ablage|Exec=$BIN/ablage|" "$SRC/data/ablage.desktop" > "$APPS/ablage.desktop"
cp "$SRC/data/icons/ablage.svg" "$ICONS/scalable/apps/ablage.svg"
cp "$SRC/data/icons/ablage-symbolic.svg" "$SRC/data/icons/ablage-full-symbolic.svg" "$ICONS/symbolic/apps/"
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$APPS" 2>/dev/null || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "$ICONS" 2>/dev/null || true

if [ "$AUTO" = 1 ]; then
  mkdir -p "$AUTOSTART"
  sed "s|^Exec=ablage|Exec=$BIN/ablage|" "$SRC/data/ablage-autostart.desktop" > "$AUTOSTART/ablage.desktop"
  echo "Autostart set up."
fi

# --- Optional: GNOME keyboard shortcut -----------------------------------------
if [ "$SHORTCUT" = 1 ]; then
  if command -v gsettings >/dev/null 2>&1 && gsettings list-schemas | grep -qx org.gnome.settings-daemon.plugins.media-keys; then
    base=/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings
    path="$base/ablage/"
    list=$(gsettings get org.gnome.settings-daemon.plugins.media-keys custom-keybindings)
    case "$list" in
      *"'$path'"*) ;;
      "@as []"|"[]") gsettings set org.gnome.settings-daemon.plugins.media-keys custom-keybindings "['$path']" ;;
      *) gsettings set org.gnome.settings-daemon.plugins.media-keys custom-keybindings "${list%]}, '$path']" ;;
    esac
    schema="org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:$path"
    gsettings set "$schema" name 'Ablage'
    gsettings set "$schema" command "$BIN/ablage --toggle"
    gsettings set "$schema" binding '<Primary><Alt>d'
    echo "GNOME shortcut Ctrl+Alt+D → ablage --toggle set up."
  else
    echo "GNOME not found – please set up the shortcut by hand (see README)."
  fi
fi

echo "Ablage installed to $DEST"
case ":$PATH:" in
  *":$BIN:"*) ;;
  *) echo "Note: $BIN is not on your PATH – log in again or add it in ~/.profile." ;;
esac
echo "Start:  ablage   (or from the application menu)"
