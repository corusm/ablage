# Ablage for Linux

This is the Linux version of the menu bar app **Ablage**. It gives you a floating window with tiles you drop files on. There's also a shelf for parking files, and an optional screenshot watcher.

It's written in Python 3 with GTK 3 (PyGObject). The tray icon uses AppIndicator / StatusNotifierItem.

## Features

| Tile | What happens when you drop files on it |
|---|---|
| **Folder** | Files are **moved** there. Hold **Ctrl** or **Alt** to **copy** them instead. If the name already exists, the new file is called "Name 2". |
| **App** (.desktop) | The files open in that app. |
| **Script** | The script runs with the files as arguments. Its last line of output shows in the window. If that line is a URL, it goes to the clipboard. |
| **Create Zip** | One file becomes `Name.zip`, several become `Archive.zip`, next to the first file. |
| **Shrink Images** | A copy is saved as `Name-small.jpg`, at most 1600 px on the long side. |
| **Convert** | A menu of target formats opens, based on the first file's type. Files of a different type are skipped. See below. |
| **Copy Path** | Copies the paths to the clipboard. |
| **Send to** | Sends the files to your phone with KDE Connect. This replaces AirDrop. The tile only appears if `kdeconnect-cli` is installed. |

### Convert

| Source | Targets |
|---|---|
| Images (via Pillow) | JPEG (transparency becomes white), PNG, WEBP, TIFF, PDF. Several images make one `Images.pdf`. |
| Video (via ffmpeg) | MP4 (H.264/AAC), MP4 720p, WebM (VP9/Opus), MKV (no re-encoding), animated GIF (480 px, 12 fps), plus audio only as MP3 or M4A. |
| Audio (via ffmpeg) | MP3, M4A (AAC), FLAC, WAV, OGG (Vorbis), OPUS. |

Results are saved next to the original, and existing files are never overwritten. The current format of the source file isn't offered in the menu. Without `ffmpeg`, the menu for video and audio only shows a hint to install it.

### More

- **Tiles:** Add tiles with **+** and remove them by right-clicking. They're saved in `~/.config/ablage/config.json`.
- **Shelf:** Drop files on the dashed area at the bottom to park them. Parked files show a thumbnail. You can drag them out into any app. Double-click opens a file, right-click shows more options.
- **Screenshots:** Turn this on with "Put Screenshots on Shelf Automatically", in the **+** menu or the tray menu. Ablage then watches your screenshot folder:
  - It picks the folder automatically, in this order: `~/Pictures/Screenshots` (GNOME, newer KDE), `~/Pictures/Bildschirmfotos`, `~/Pictures`. In `~/Pictures`, only files that look like screenshots count.
  - You can set the folder yourself with "Choose Screenshot Folder …".
  - Each new screenshot goes on the shelf, and a small preview pops up for 5 seconds. You can drag the screenshot straight out of the preview. The preview stays open while the pointer is over it.
- **Shelf:** kept between restarts (in `~/.local/state/ablage/shelf.json`).
- **Closing the window:** press Esc or click ×. After a successful action, the window closes by itself after about a second.

> On Linux, tray icons can't accept drops. On **X11**, Ablage opens its window as soon as you drag a file onto the right half of the panel bar that holds the tray (the top bar on GNOME/Ubuntu, the bottom panel on KDE, Cinnamon or Xfce); keep dragging and drop on a tile. On **Wayland** apps can't see the pointer outside their own windows, so open the window first with your keyboard shortcut, the tray menu or a middle click on the icon.
>
> If it doesn't open, start Ablage with `ABLAGE_DEBUG=1 ablage` in a terminal: it prints when it sees a drag and when the drag reaches the bar.

## Installation

### 1. Install packages

**Debian / Ubuntu / Mint:**
```bash
sudo apt install python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 python3-pil
```

**Fedora:**
```bash
sudo dnf install python3-gobject python3-cairo gtk3 libappindicator-gtk3 python3-pillow
```

**Arch:**
```bash
sudo pacman -S python-gobject python-cairo gtk3 libayatana-appindicator python-pillow
```

**Optional:**
- **ffmpeg**, for converting video and audio. Install it with `sudo apt install ffmpeg` (Debian/Ubuntu) or `sudo pacman -S ffmpeg` (Arch). On Fedora, use `sudo dnf install ffmpeg` from [RPM Fusion](https://rpmfusion.org/). Fedora's own `ffmpeg-free` doesn't include the H.264 encoder, so the MP4 targets won't work with it.
- **kdeconnect**, for "Send to". Install it and pair your phone.

pycairo (`python3-gi-cairo` / `python-cairo`) draws the colored tile badges. Without it, the tiles fall back to plain theme icons.

`requirements.txt` is only for pip installs. The distribution packages above are easier, because otherwise pip has to build PyGObject against the GTK libraries.

### 2. Install Ablage

```bash
./install.sh --autostart
```

This copies everything to `~/.local/share/ablage` and creates the launcher `~/.local/bin/ablage`, a menu entry and the icon. No sudo is needed. `--autostart` starts Ablage in the background when you log in. `./install.sh --uninstall` removes everything again.

To try it without installing, run `bin/ablage` straight from this folder.

### 3. GNOME: make the tray icon visible

Stock GNOME doesn't show tray icons. You need the **AppIndicator and KStatusNotifierItem Support** extension. It's already on in Ubuntu. Elsewhere, install it, for example:
```bash
sudo apt install gnome-shell-extension-appindicator
```
On Fedora the package is also called `gnome-shell-extension-appindicator`. Log out and back in afterwards. Ablage also works without a tray icon, through the keyboard shortcut.

KDE Plasma, XFCE, Cinnamon and MATE show the icon without any extension.

## Global keyboard shortcut

Only one Ablage runs at a time. Later calls go to the running instance over D-Bus (`Gio.Application`). So bind this command to a shortcut in your desktop environment:

```bash
ablage --toggle
```

It's best to use the full path, `~/.local/bin/ablage --toggle`. Ctrl+Alt+D is a good choice, matching ⌃⌥D on the Mac.

- **GNOME:** `./install.sh --gnome-shortcut` sets it up for you. To do it by hand: Settings → Keyboard → View and Customize Shortcuts → Custom Shortcuts → "+".
- **KDE Plasma:** System Settings → Keyboard → Shortcuts → "Add New" → Command or Script.
- **XFCE:** Settings → Keyboard → Application Shortcuts → "Add".
- **Cinnamon / MATE:** Keyboard → Shortcuts → Custom Shortcuts.

If Ctrl+Alt+D is already taken, pick another shortcut. Some XFCE setups use it for "Show desktop".

Other commands:

```text
ablage              show the window (starts Ablage if needed)
ablage --toggle     show/hide the window
ablage --background start with the tray icon only
ablage --quit       quit
ablage FILE …       put files on the shelf (also works via "Open With → Ablage")
```

## Your own scripts

There's an example in `scripts/prepend-date.sh`. Ablage passes the dropped files as arguments:

- Executable scripts run directly, using their shebang. Others run with `bash`.
- The last line of output becomes the status message.
- If that line starts with `http://` or `https://`, it's copied to the clipboard. That's handy for upload scripts.

## Tests

The file actions live in `ablage/core.py`, and the badge drawing and CSS in `ablage/style.py`. Neither needs GTK. They cover move, copy, zip, shrink and convert, including how the ffmpeg commands are built, plus scripts, config and screenshot detection.

```bash
python3 -m unittest discover -s tests
```

The ffmpeg tests use a stand-in script, so you don't need ffmpeg installed to run them.

## Differences from the macOS version

- You drop files on the window, not on the tray icon. On X11, dragging onto the panel bar opens the window.
- "Send to" with KDE Connect replaces AirDrop.
- Linux has no Shortcuts app, so scripts take that role.
- To copy instead of move, hold Ctrl/Alt instead of ⌥. On Wayland the key doesn't always reach the app, depending on the compositor. In that case the files are moved. To copy, use a script or "Open With".
- Convert uses Pillow and ffmpeg instead of the system frameworks, so the target formats differ slightly: WEBP instead of HEIC, and no MOV/HEVC.
- On Wayland, the compositor decides where the window and the screenshot popup appear. On X11, the window opens at the pointer and the popup at the top right.
- Compressing PDFs and converting documents aren't available on Linux yet.
