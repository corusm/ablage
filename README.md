<div align="center">

<img src="assets/logo.png" width="160" alt="Ablage logo">

# Ablage

**Drop files on your menu bar and let Ablage do the rest.**

Move, copy, zip, convert, compress PDFs, AirDrop, or just park files for later.
All in one drag, no Finder juggling.

[![macOS](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](#-macos)
[![Linux](https://img.shields.io/badge/Linux-GTK%203-FCC624?logo=linux&logoColor=black)](#-linux)
[![Swift](https://img.shields.io/badge/Swift-SwiftUI%20%2B%20AppKit-F05138?logo=swift&logoColor=white)](macos/Sources)
[![Python](https://img.shields.io/badge/Python-3%20%2B%20PyGObject-3776AB?logo=python&logoColor=white)](linux/ablage)
[![ffmpeg](https://img.shields.io/badge/ffmpeg-optional-007808?logo=ffmpeg&logoColor=white)](#-ffmpeg)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue)](LICENSE)

[**⬇️ Download**](../../releases/latest) · [Website](https://leinz.dev/ablage/) · [Features](#-features) · [Install](#-install) · [Custom scripts](#-custom-scripts--shortcuts) · [Build](#%EF%B8%8F-build-it-yourself)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/screenshot-panel-dark.png">
  <img src="assets/screenshot-panel.png" width="440" alt="Ablage panel with action tiles and the shelf">
</picture>

<br><br>

<a href="https://leinz.dev/ablage/"><img src="docs/media/demo-poster.jpg" width="640" alt="Demo video: see Ablage in action"></a><br>
<sub>▶️ <a href="https://leinz.dev/ablage/">Watch the demo (37 s)</a></sub>

</div>

---

## ✨ Features

Ablage lives as a small icon in your menu bar (macOS) or system tray (Linux). Drag files onto it or press **⌃⌥D**, and a grid of tiles pops up. Every tile is an action.

| | Tile | What happens |
|---|---|---|
| 📁 | **Folders** | Files are **moved** there. Hold **⌥** (Linux: Ctrl/Alt) to **copy**. Nothing is ever overwritten: `Name` becomes `Name 2`. |
| 🚀 | **Apps** | Opens the files in that app. |
| 📡 | **AirDrop** | Sends the files via AirDrop (Linux: to your phone via KDE Connect). |
| 🗜️ | **Create Zip** | Packs files and folders into a zip archive. |
| 🖼️ | **Resize Images** | Saves a copy at max. 1600 px as `Name-small.jpg`. |
| 📕 | **Compress PDF** | Recompresses the images inside a PDF and keeps text sharp. Typically **80–90 % smaller**. *(macOS)* |
| 🔄 | **Convert** | Images, PDFs, video, audio and documents to other formats ([see below](#-convert)). |
| 🔗 | **Copy Path** | Puts the file paths on the clipboard. |
| ⚙️ | **Custom scripts** | Any shell, Python or other script as a tile. |
| ✨ | **Shortcuts** | Any Apple Shortcut as a tile. *(macOS)* |

### 🗂️ The shelf

A parking spot for files. Drop them on the shelf and drag them out later into Mail, Slack, another folder, wherever. With real thumbnails; double-click opens a file. The shelf is kept when Ablage restarts or updates.

### 📸 Collect screenshots & screen recordings automatically

<img src="assets/screenshot-toast.png" width="300" align="right" alt="Screenshot preview popup">

Turn it on, and every new screenshot lands on the shelf automatically. So does every screen recording (⇧⌘5) once you stop it *(macOS)*. A small **preview popup** appears that you can drag the file straight out of, so you never have to dig through your desktop again.

It stays put while your mouse is over it and fades away after 5 seconds.

<br clear="right">

### 🔄 Convert

Drop files on **Convert**, and a menu shows the formats that fit:

| From | To |
|---|---|
| Images (incl. HEIC from iPhone) | JPEG · PNG · HEIC · TIFF · WebP¹ · PDF (several images → one PDF) |
| PDF | PNG/JPEG per page · text · **merge** several PDFs |
| Video (MP4, MOV, MKV¹, WebM¹, AVI¹ …) | **MP4 – plays everywhere**¹ · MP4 720p · compressed MP4 · MOV (HEVC) · WebM (VP9)¹ · MKV¹ · **GIF**¹ · audio only (MP3¹ / M4A / WAV¹) |
| Audio (MP3, M4A, WAV, FLAC¹, OGG¹, Opus¹ …) | MP3¹ · M4A · FLAC¹ · WAV · OGG¹ · Opus¹ · AIFF |
| Documents | DOCX · RTF · TXT · HTML · ODT *(macOS)* |

¹ needs [ffmpeg](#-ffmpeg)

**MP4 – plays everywhere** is the quick fix for WebM, MKV and friends: if the video and audio already are H.264/HEVC and AAC/MP3, it only repackages them (seconds, no quality loss); otherwise the Mac's hardware encoder converts it.

Everything runs locally. Nothing is uploaded, and your original file is always kept.

### 🧰 PDF Workshop *(add-on, macOS)*

Turn it on in **＋ → Add-ons**, and a **PDF Workshop** tile appears. Drop PDFs (or images) on it, or click it, and a big window opens with every page as a thumbnail (fullscreen with ⌃⌘F):

- **Arrange** pages by dragging, also across documents; each document has its own colour
- **Rotate** (⌘L / ⌘R) and **delete** (⌫) pages, with undo (⌘Z)
- **Mix** documents page by page, e.g. front and back scans (optionally with the second one backwards)
- **Split** into single pages, every n pages, or at the selected pages
- **Save** as a new PDF (⌘S), **export** the selection (⌘E), or drag pages straight out into Finder or Mail

Your originals are never changed, and every result also lands on the shelf. A Linux version is planned.

### 🎬 WebM → MP4 automatically *(add-on, macOS)*

Turn on **＋ → Add-ons → Turn New WebM/MKV/AVI Videos into MP4**, and every new WebM, MKV, AVI, FLV, WMV, MPEG, OGV … that lands in Downloads (or a folder you pick) becomes an MP4 next to it, ready on the shelf. Optionally the original goes to the Trash. Needs [ffmpeg](#-ffmpeg).

### ☁️ Upload & copy link *(add-on, macOS)*

**＋ → Add-ons → Add Cloud for Uploads…** adds a tile for your cloud. Drop files on it: they're uploaded to an **Ablage** folder, and a share link is on your clipboard. Several files go into a dated subfolder and you get one link for all of them; folders are zipped first.

- **Nextcloud / ownCloud**: enter the address, log in in your browser, done. Ablage gets its own app password, which you can revoke in the web settings anytime. Servers without the browser login take a user name and app password.
- **WebDAV**: any server with a WebDAV login, e.g. university "Sync & Share" services that show a separate WebDAV account. Enter the WebDAV address, user name and password. If the server also speaks the Nextcloud/ownCloud sharing API you get a public link; otherwise Ablage copies the file's WebDAV address.
- **pCloud** (EU and US): log in once; Ablage keeps only a login token, not your password.

Logins are stored in your Keychain. Right-click a cloud tile → **Remove** to delete it and its login.

### ⬆️ Updates

When a new version is out, a highlighted **Install & Restart** banner appears at the top of the panel (on Linux, also at the top of the tray menu). One click downloads the release, checks it, swaps it in and restarts Ablage. Turn on **Install Updates Automatically** in the **+** menu to skip the click; Ablage then updates while the panel is closed and the shelf is empty, so you never lose parked files. **Check for Updates…** checks right away.

---

## 📦 Install

### 🍎 macOS

1. Download **[Ablage-macOS.dmg](../../releases/latest)** and open it
2. Drag **Ablage** onto **Applications**
3. Launch Ablage from your Applications folder

> **"Ablage" Not Opened?** Ablage isn't notarized by Apple yet, so macOS blocks it on first launch.
> Click **Done** (not *Move to Trash*), then open **System Settings → Privacy & Security**,
> scroll down to *"Ablage" was blocked …* and click **Open Anyway**. You only have to do this once.
>
> Or, in Terminal:
> ```bash
> xattr -dr com.apple.quarantine /Applications/Ablage.app
> ```

Prefer a zip? `Ablage-macOS.zip` is in the release too.

Runs on **Apple Silicon and Intel** (universal binary), **macOS 14 Sonoma** or later.

### 🐧 Linux

1. Download **[Ablage-Linux.tar.gz](../../releases/latest)** and extract it
2. Install the dependencies:

   ```bash
   # Debian / Ubuntu / Mint
   sudo apt install python3-gi gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 python3-pil ffmpeg
   ```
   ```bash
   # Fedora
   sudo dnf install python3-gobject gtk3 libappindicator-gtk3 python3-pillow ffmpeg
   ```
   ```bash
   # Arch
   sudo pacman -S python-gobject gtk3 libayatana-appindicator python-pillow ffmpeg
   ```
3. Install (no sudo, goes to `~/.local`):
   ```bash
   ./install.sh --autostart
   ```

On X11, dragging a file onto the right half of the top bar (where the tray icon is) opens Ablage, like the menu bar icon on the Mac. Keyboard shortcut, GNOME tray and more details are in the [Linux README](linux/README.md).

### 🎬 ffmpeg

ffmpeg is **optional**. Without it, Ablage converts the formats macOS supports out of the box. With it, you get WebM, MKV, GIF, MP3, FLAC, OGG, Opus, WebP and many more input formats.

```bash
brew install ffmpeg          # macOS
```
```bash
sudo apt install ffmpeg      # Debian / Ubuntu
```

Ablage finds ffmpeg automatically (Homebrew, MacPorts, `/usr/local` or your `PATH` on Linux). No restart needed.

---

## ⌨️ Usage

| Action | How |
|---|---|
| Open Ablage | Drag files onto the menu bar icon · click the icon · **⌃⌥D** |
| Change the shortcut | **＋** → Keyboard Shortcut… → press the new keys (**⌫** turns it off) |
| Start at login | **＋** → Open at Login *(macOS; on Linux: `./install.sh --autostart`)* |
| Copy instead of move | Hold **⌥** while dropping on a folder |
| Add a tile | **＋** → folder / app / script / shortcut |
| Remove a tile | Right-click the tile |
| Reorder tiles | Drag a tile onto another one: it takes that spot |
| See your version | Bottom left of the panel, or the **＋** menu |
| Close | **Esc** or click anywhere else |

---

## 🧩 Custom scripts & shortcuts

Any executable script can become a tile. Ablage passes the dropped files as arguments:

```bash
#!/bin/zsh
# Example: prefix every file name with today's date
d=$(date +%Y-%m-%d)
for f in "$@"; do
  mv -n "$f" "$(dirname "$f")/$d $(basename "$f")"
done
echo "Renamed $# file(s)"
```

- The **last line of output** is shown in the Ablage panel.
- If it's a **URL**, it's copied to the clipboard automatically. Perfect for your own upload scripts (S3, Nextcloud, your own server …).
- On macOS you can also add any **Shortcut** as a tile. It receives the files as input.

Examples are in [`macos/scripts`](macos/scripts) and [`linux/scripts`](linux/scripts).

---

## 🛠️ Build it yourself

**macOS:** All you need is Xcode or the Command Line Tools, no Xcode project.

```bash
cd macos
./build.sh            # → build/Ablage.app
./build.sh --release  # → also build/Ablage-macOS.dmg + .zip
```

**Linux:** Nothing to build, just run it:

```bash
cd linux
bin/ablage
python3 -m unittest discover -s tests   # tests for the file actions
```

**Releases:** GitHub Actions tests and builds every push. Pushing a tag like `v1.4.0` (matching the versions in `macos/build.sh` and `linux/ablage/__init__.py`) builds all downloads, checks them for private data (`scripts/check-release.sh`) and creates a draft release to publish.

### Project structure

```
├── macos/
│   ├── Sources/main.swift      # app, menu bar, panel, shelf, screenshots, hotkey
│   ├── Sources/Convert.swift   # Compress PDF & Convert (incl. ffmpeg)
│   ├── Sources/Updater.swift   # update check & self-update
│   ├── Sources/Settings.swift  # keyboard shortcut, open at login
│   ├── Sources/Workshop.swift  # PDF Workshop add-on
│   ├── Sources/Video.swift     # MP4 conversion & WebM watcher
│   ├── Sources/Cloud.swift     # cloud upload tiles (Nextcloud, pCloud)
│   ├── assets/                 # app icon (Icon Composer), DMG background
│   └── build.sh
├── linux/
│   ├── ablage/core.py          # file actions (no GUI, tested)
│   ├── ablage/app.py           # GTK UI & tray
│   └── install.sh
├── scripts/                    # Linux packaging, release privacy check
├── .github/workflows/          # CI and tagged releases
└── assets/                     # logo & screenshots
```

---

## 🔒 Privacy

No tracking, no telemetry. Every action runs locally. The only network request Ablage makes on its own is the update check: a few times a day it asks GitHub for the latest release of this repo (no identifiers beyond the version number in the user agent). Uploads only happen when you drop files on a cloud tile you added yourself, and they go straight to that server.

---

## 📄 License

[MIT](LICENSE). Use it, change it, share it.

<div align="center">
<sub>Made with ❤️ & Claude</sub>
</div>
