"""Ablage – core logic without GTK.

Everything here is plain Python (Pillow only for image work, ffmpeg only as an
external command) and can be tested without a Linux desktop. The GTK UI in
``app.py`` only calls into these functions.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import uuid
import zipfile
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Iterable, Optional

# ---------------------------------------------------------------------------
# Model & configuration
# ---------------------------------------------------------------------------

KINDS = ("folder", "app", "script")


@dataclass
class Target:
    """A tile: folder, app (.desktop ID or path) or script."""

    kind: str
    path: str
    id: str = field(default_factory=lambda: str(uuid.uuid4()))

    @property
    def name(self) -> str:
        if self.kind == "app":
            base = os.path.basename(self.path)
            return base[:-8] if base.endswith(".desktop") else base
        if self.kind == "script":
            return Path(self.path).stem
        return os.path.basename(self.path.rstrip("/")) or self.path


@dataclass
class Config:
    targets: list[Target] = field(default_factory=list)
    screenshots_to_shelf: bool = False
    screenshot_dir: Optional[str] = None  # None = detect automatically
    auto_update: bool = False  # install new releases without asking
    tile_order: list[str] = field(default_factory=list)  # tile ids, see ordered_tile_ids


def config_path() -> Path:
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(Path.home(), ".config")
    return Path(base) / "ablage" / "config.json"


def shelf_path() -> Path:
    base = os.environ.get("XDG_STATE_HOME") or os.path.join(Path.home(), ".local", "state")
    return Path(base) / "ablage" / "shelf.json"


def load_shelf(path: Path) -> list[str]:
    """Files parked on the shelf last time – only those that still exist."""
    try:
        raw = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    if not isinstance(raw, list):
        return []
    return [p for p in raw if isinstance(p, str) and os.path.lexists(p)]


def save_shelf(paths: list[str], path: Path) -> None:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(list(paths), indent=2, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def default_targets(dirs: Iterable[str]) -> list[Target]:
    return [Target("folder", d) for d in dirs if os.path.isdir(d)]


def load_config(path: Path, default_dirs: Iterable[str] = ()) -> Config:
    """Load the configuration. Missing or broken → default tiles.

    Folders/scripts that no longer exist are dropped on load (as in the macOS
    version). Apps are checked later by the UI.
    """
    try:
        raw = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return Config(targets=default_targets(default_dirs))
    targets = []
    for t in raw.get("targets", []):
        try:
            tgt = Target(kind=t["kind"], path=t["path"], id=t.get("id") or str(uuid.uuid4()))
        except (KeyError, TypeError):
            continue
        if tgt.kind not in KINDS:
            continue
        if tgt.kind in ("folder", "script") and not os.path.exists(tgt.path):
            continue
        targets.append(tgt)
    return Config(
        targets=targets,
        screenshots_to_shelf=bool(raw.get("screenshots_to_shelf", False)),
        screenshot_dir=raw.get("screenshot_dir") or None,
        auto_update=bool(raw.get("auto_update", False)),
        tile_order=[str(x) for x in raw.get("tile_order", []) if isinstance(x, str)],
    )


def save_config(cfg: Config, path: Path) -> None:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    data = {
        "targets": [asdict(t) for t in cfg.targets],
        "screenshots_to_shelf": cfg.screenshots_to_shelf,
        "screenshot_dir": cfg.screenshot_dir,
        "auto_update": cfg.auto_update,
        "tile_order": cfg.tile_order,
    }
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


# ---------------------------------------------------------------------------
# File actions
# ---------------------------------------------------------------------------


def ordered_tile_ids(all_ids: list[str], order: list[str]) -> list[str]:
    """Tiles in the saved order; tiles that aren't in it yet go at the end."""
    known = [i for i in order if i in all_ids]
    return known + [i for i in all_ids if i not in known]


def move_tile(ids: list[str], tile: str, onto: str) -> list[str]:
    """Move ``tile`` to where ``onto`` is (dragging a tile onto another takes its place)."""
    if tile == onto or tile not in ids or onto not in ids:
        return list(ids)
    out = [i for i in ids if i != tile]
    out.insert(ids.index(onto), tile)
    return out


def unique_path(p: str | Path) -> Path:
    """"Name.ext" → "Name 2.ext", "Name 3.ext" … if it already exists."""
    p = Path(p)
    if not os.path.lexists(p):
        return p
    # Folders (and files without an extension) keep their full name as the stem.
    stem, suffix = (p.name, "") if p.is_dir() or not p.suffix else (p.stem, p.suffix)
    i = 2
    while True:
        c = p.with_name(f"{stem} {i}{suffix}")
        if not os.path.lexists(c):
            return c
        i += 1


def sibling(src: str | Path, ext: str, suffix: str = "") -> Path:
    """Free output path next to ``src`` with a new extension (never overwrites)."""
    src = Path(src)
    return unique_path(src.with_name(f"{src.stem}{suffix}.{ext}"))


@dataclass
class TransferResult:
    done: list[Path] = field(default_factory=list)  # destination paths
    moved_sources: list[Path] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)
    skipped: int = 0


def transfer(sources: Iterable[str | Path], folder: str | Path, copy: bool) -> TransferResult:
    """Move (or copy) files/folders into ``folder``.

    Name conflicts become "Name 2". When moving a file that is already in the
    target folder, nothing happens (counted as skipped).
    """
    folder = Path(folder)
    res = TransferResult()
    if not folder.is_dir():
        res.errors.append(f"Folder not found: {folder}")
        return res
    for s in sources:
        src = Path(s)
        try:
            if not os.path.lexists(src):
                raise FileNotFoundError(f"{src.name} no longer exists")
            if not copy and src.parent.resolve() == folder.resolve():
                res.skipped += 1
                continue
            if src.is_dir() and not src.is_symlink():
                r_src, r_dst = src.resolve(), folder.resolve()
                if r_dst == r_src or r_src in r_dst.parents:
                    raise OSError(f"Can't put {src.name} inside itself")
            dest = unique_path(folder / src.name)
            if copy:
                if src.is_dir() and not src.is_symlink():
                    shutil.copytree(src, dest, symlinks=True)
                else:
                    shutil.copy2(src, dest, follow_symlinks=False)
            else:
                shutil.move(str(src), str(dest))
                res.moved_sources.append(src)
            res.done.append(dest)
        except (OSError, shutil.Error) as e:
            res.errors.append(str(e))
    return res


def transfer_message(res: TransferResult, folder_name: str, copy: bool) -> tuple[str, bool]:
    """Status line + whether the window may close afterwards."""
    if res.errors:
        return f"Error: {res.errors[0]}", False
    if not res.done and res.skipped:
        return f"Already in {folder_name}", False
    verb = "copied" if copy else "moved"
    return f"{len(res.done)} file(s) {verb} to {folder_name}", True


def _add_to_zip(zf: zipfile.ZipFile, src: Path, arc: str) -> None:
    if src.is_dir() and not src.is_symlink():
        zf.write(src, arc + "/")
        for root, dirs, files in os.walk(src):
            dirs.sort()
            rel_root = os.path.relpath(root, src)
            for d in dirs:
                zf.write(os.path.join(root, d), os.path.normpath(os.path.join(arc, rel_root, d)) + "/")
            for f in sorted(files):
                full = os.path.join(root, f)
                if os.path.islink(full) and not os.path.exists(full):
                    continue  # broken link
                zf.write(full, os.path.normpath(os.path.join(arc, rel_root, f)))
    else:
        zf.write(src, arc)


def make_zip(sources: list[str | Path]) -> Path:
    """One file/folder → "Name.zip" (folder included), several → "Archive.zip".

    The archive is created next to the first file. Entries with the same name
    from different folders become "Name 2" etc.
    """
    if not sources:
        raise ValueError("No files")
    srcs = [Path(s) for s in sources]
    first = srcs[0]
    out = unique_path(first.parent / (first.name + ".zip" if len(srcs) == 1 else "Archive.zip"))
    used: set[str] = set()
    try:
        with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for s in srcs:
                arc = s.name
                if arc in used:
                    stem, suf = (s.stem, s.suffix) if s.is_file() else (s.name, "")
                    i = 2
                    while f"{stem} {i}{suf}" in used:
                        i += 1
                    arc = f"{stem} {i}{suf}"
                used.add(arc)
                _add_to_zip(zf, s, arc)
    except BaseException:
        out.unlink(missing_ok=True)
        raise
    return out


MAX_SIDE = 1600


def _flatten_rgb(im):
    """Image → RGB; transparency is composited onto white (for JPEG/PDF)."""
    from PIL import Image

    if im.mode in ("RGBA", "LA") or (im.mode == "P" and "transparency" in im.info):
        im = im.convert("RGBA")
        bg = Image.new("RGB", im.size, (255, 255, 255))
        bg.paste(im, mask=im.getchannel("A"))
        return bg
    return im if im.mode == "RGB" else im.convert("RGB")


def shrink_image(src: str | Path, max_side: int = MAX_SIDE, quality: int = 80) -> Optional[Path]:
    """Shrink an image to at most ``max_side`` px (long side) as "Name-small.jpg".

    Returns the new path, or ``None`` if it isn't a readable image. Smaller
    images are not upscaled but still saved as JPEG.
    """
    from PIL import Image, ImageOps, UnidentifiedImageError

    src = Path(src)
    try:
        with Image.open(src) as im:
            im = ImageOps.exif_transpose(im)
            im.thumbnail((max_side, max_side), Image.LANCZOS)
            im = _flatten_rgb(im)
            out = sibling(src, "jpg", "-small")
            im.save(out, "JPEG", quality=quality, optimize=True)
            return out
    except (UnidentifiedImageError, OSError, ValueError):
        return None


def shrink_images(sources: Iterable[str | Path]) -> list[Path]:
    return [p for p in (shrink_image(s) for s in sources if Path(s).is_file()) if p]


# ---------------------------------------------------------------------------
# Convert (images via Pillow, video/audio via ffmpeg)
# ---------------------------------------------------------------------------

IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".tif", ".tiff", ".avif", ".heic"}
VIDEO_EXTS = {".mp4", ".m4v", ".mov", ".mkv", ".webm", ".avi", ".wmv", ".flv", ".mpg", ".mpeg",
              ".3gp", ".ts", ".mts", ".m2ts", ".ogv"}
AUDIO_EXTS = {".mp3", ".m4a", ".aac", ".wav", ".flac", ".ogg", ".oga", ".opus", ".wma", ".aif",
              ".aiff", ".alac", ".amr"}


def file_category(path: str | Path) -> str:
    """"image", "video", "audio" or "other" (by file extension)."""
    ext = Path(path).suffix.lower()
    if ext in IMAGE_EXTS:
        return "image"
    if ext in VIDEO_EXTS:
        return "video"
    if ext in AUDIO_EXTS:
        return "audio"
    return "other"


# (label, Pillow format, output extension, source extensions that are already this format)
IMAGE_TARGETS = [
    ("JPEG", "JPEG", "jpg", {".jpg", ".jpeg"}),
    ("PNG", "PNG", "png", {".png"}),
    ("WEBP", "WEBP", "webp", {".webp"}),
    ("TIFF", "TIFF", "tiff", {".tif", ".tiff"}),
]


def convert_image(src: str | Path, fmt: str) -> Path:
    """Convert one image to ``fmt`` (JPEG/PNG/WEBP/TIFF), saved next to the original."""
    from PIL import Image, ImageOps

    entry = next((t for t in IMAGE_TARGETS if t[1] == fmt), None)
    if entry is None:
        raise ValueError(f"Unsupported format: {fmt}")
    src = Path(src)
    with Image.open(src) as im:
        im.seek(0)  # animated images: first frame
        im = ImageOps.exif_transpose(im)
        if fmt == "JPEG":
            im = _flatten_rgb(im)
        elif im.mode == "P":
            im = im.convert("RGBA")
        elif im.mode not in ("RGB", "RGBA", "L", "LA"):
            im = im.convert("RGBA" if "A" in im.getbands() else "RGB")
        out = sibling(src, entry[2])
        opts = {"JPEG": {"quality": 90, "optimize": True}, "WEBP": {"quality": 85},
                "TIFF": {"compression": "tiff_lzw"}, "PNG": {"optimize": True}}[fmt]
        try:
            im.save(out, fmt, **opts)
        except BaseException:
            out.unlink(missing_ok=True)
            raise
        return out


def images_to_pdf(sources: list[str | Path]) -> Path:
    """One image → "Name.pdf", several → one "Images.pdf" next to the first."""
    from PIL import Image, ImageOps

    if not sources:
        raise ValueError("No images")
    pages = []
    for s in sources:
        with Image.open(s) as im:
            pages.append(_flatten_rgb(ImageOps.exif_transpose(im)))
    first = Path(sources[0])
    out = sibling(first, "pdf") if len(sources) == 1 else unique_path(first.parent / "Images.pdf")
    pages[0].save(out, "PDF", save_all=True, append_images=pages[1:], resolution=72.0)
    return out


H264 = ["-c:v", "libx264", "-crf", "23", "-preset", "medium", "-pix_fmt", "yuv420p",
        "-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart"]
GIF_FILTER = "fps=12,scale=480:-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse"


@dataclass(frozen=True)
class FFmpegPreset:
    key: str
    label: str
    ext: str
    args: tuple
    suffix: str = ""


VIDEO_PRESETS = [
    FFmpegPreset("mp4", "MP4 (H.264)", "mp4", tuple(H264)),
    FFmpegPreset("mp4-720p", "MP4 720p (smaller)", "mp4", ("-vf", "scale=-2:720", *H264), "-720p"),
    FFmpegPreset("webm", "WebM (VP9)", "webm",
                 ("-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-c:a", "libopus", "-b:a", "128k")),
    FFmpegPreset("mkv", "MKV (no re-encoding)", "mkv", ("-map", "0", "-c", "copy")),
    FFmpegPreset("gif", "GIF (animated)", "gif", ("-filter_complex", GIF_FILTER, "-an")),
]
VIDEO_AUDIO_PRESETS = [
    FFmpegPreset("video-mp3", "Audio only → MP3", "mp3", ("-vn", "-c:a", "libmp3lame", "-q:a", "2")),
    FFmpegPreset("video-m4a", "Audio only → M4A", "m4a", ("-vn", "-c:a", "aac", "-b:a", "192k")),
]
AUDIO_PRESETS = [
    FFmpegPreset("mp3", "MP3", "mp3", ("-vn", "-c:a", "libmp3lame", "-q:a", "2")),
    FFmpegPreset("m4a", "M4A (AAC)", "m4a", ("-vn", "-c:a", "aac", "-b:a", "192k")),
    FFmpegPreset("flac", "FLAC", "flac", ("-vn", "-c:a", "flac")),
    FFmpegPreset("wav", "WAV", "wav", ("-vn", "-c:a", "pcm_s16le")),
    FFmpegPreset("ogg", "OGG (Vorbis)", "ogg", ("-vn", "-c:a", "libvorbis", "-q:a", "5")),
    FFmpegPreset("opus", "OPUS", "opus", ("-vn", "-c:a", "libopus", "-b:a", "128k")),
]
PRESETS = {p.key: p for p in VIDEO_PRESETS + VIDEO_AUDIO_PRESETS + AUDIO_PRESETS}


def ffmpeg_available() -> bool:
    return shutil.which("ffmpeg") is not None


def ffmpeg_command(src: str | Path, preset_key: str) -> tuple[list[str], Path]:
    """Argument list for ffmpeg plus the (free) output path. Never overwrites (``-n``)."""
    p = PRESETS[preset_key]
    out = sibling(src, p.ext, p.suffix)
    cmd = ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-n",
           "-i", str(src), *p.args, str(out)]
    return cmd, out


def run_ffmpeg(src: str | Path, preset_key: str) -> Path:
    """Run one conversion. Raises ``RuntimeError`` with ffmpeg's last stderr line."""
    cmd, out = ffmpeg_command(src, preset_key)
    try:
        p = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL)
    except OSError as e:
        raise RuntimeError(str(e)) from e
    if p.returncode != 0:
        if out.exists():
            out.unlink()  # remove half-written output
        lines = [l.strip() for l in p.stderr.decode("utf-8", "replace").splitlines() if l.strip()]
        raise RuntimeError(lines[-1] if lines else f"ffmpeg exited with code {p.returncode}")
    return out


@dataclass(frozen=True)
class MenuEntry:
    """One line of the Convert menu. ``action`` None → disabled; label "-" → separator."""

    label: str
    action: Optional[tuple] = None


SEPARATOR = MenuEntry("-")
FFMPEG_MISSING = "Install ffmpeg for video/audio conversion"


def convert_menu(paths: list[str], has_ffmpeg: bool) -> tuple[list[str], list[MenuEntry]]:
    """Menu for the Convert tile, based on the first file's type.

    Returns the matching files (same category as the first) and the menu
    entries. The first entry is always a disabled header. An empty file list
    means: nothing to convert.
    """
    if not paths:
        return [], []
    cat = file_category(paths[0])
    if cat == "other":
        return [], [MenuEntry("Can't convert this format (yet)")]
    files = [p for p in paths if file_category(p) == cat]
    header = (f"Only {len(files)} of {len(paths)} files match" if len(files) < len(paths)
              else "Convert to …")
    entries = [MenuEntry(header)]
    src_ext = Path(paths[0]).suffix.lower()

    if cat == "image":
        for label, fmt, _ext, same in IMAGE_TARGETS:
            if src_ext not in same:
                entries.append(MenuEntry(label, ("image", fmt)))
        entries.append(SEPARATOR)
        entries.append(MenuEntry("PDF (all images in one)" if len(files) > 1 else "PDF", ("pdf",)))
        return files, entries

    if not has_ffmpeg:
        entries.append(MenuEntry(FFMPEG_MISSING))
        return files, entries

    def usable(p: FFmpegPreset) -> bool:
        return p.suffix or "." + p.ext != src_ext

    if cat == "video":
        entries += [MenuEntry(p.label, ("ffmpeg", p.key)) for p in VIDEO_PRESETS if usable(p)]
        entries.append(SEPARATOR)
        entries += [MenuEntry(p.label, ("ffmpeg", p.key)) for p in VIDEO_AUDIO_PRESETS]
    else:
        entries += [MenuEntry(p.label, ("ffmpeg", p.key)) for p in AUDIO_PRESETS if usable(p)]
    return files, entries


def run_convert(action: tuple, files: list[str]) -> tuple[list[Path], Optional[str]]:
    """Run a menu action on all files. Returns (outputs, last error or None)."""
    outs: list[Path] = []
    err: Optional[str] = None
    if action[0] == "pdf":
        try:
            outs.append(images_to_pdf(files))
        except Exception as e:  # noqa: BLE001 – reported in the status line
            err = str(e)
        return outs, err
    for f in files:
        try:
            if action[0] == "image":
                outs.append(convert_image(f, action[1]))
            elif action[0] == "ffmpeg":
                outs.append(run_ffmpeg(f, action[1]))
            else:
                raise ValueError(f"Unknown action: {action[0]}")
        except Exception as e:  # noqa: BLE001
            err = str(e)
    return outs, err


def convert_message(outs: list[Path], err: Optional[str]) -> tuple[str, bool]:
    """Status line + whether the window may close afterwards."""
    if not outs:
        return "Failed" + (f": {err}" if err else ""), False
    msg = f"{len(outs)} file(s) created"
    if err:
        return f"{msg} · Error: {err}", False
    return msg, True


# ---------------------------------------------------------------------------
# Scripts
# ---------------------------------------------------------------------------


def script_command(script: str, files: list[str]) -> list[str]:
    """Executable scripts run directly, others with bash (or /bin/sh)."""
    if os.access(script, os.X_OK) and os.path.isfile(script):
        return [script, *files]
    shell = shutil.which("bash") or "/bin/sh"
    return [shell, script, *files]


def run_script(script: str, files: list[str], timeout: Optional[float] = None) -> tuple[int, str]:
    first_dir = os.path.dirname(files[0]) if files else ""
    try:
        p = subprocess.run(
            script_command(script, files),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL,
            timeout=timeout,
            cwd=first_dir if os.path.isdir(first_dir) else None,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        return -1, str(e)
    return p.returncode, p.stdout.decode("utf-8", "replace")


@dataclass
class ScriptResult:
    message: str
    ok: bool
    clipboard: Optional[str] = None


def script_result(code: int, output: str, name: str) -> ScriptResult:
    """Show the last non-empty output line; if it is a URL → clipboard."""
    lines = [l.strip() for l in output.splitlines() if l.strip()]
    last = lines[-1] if lines else ""
    if code != 0:
        return ScriptResult(f"{name} failed: {last or f'code {code}'}", ok=False)
    if last.startswith(("http://", "https://")):
        return ScriptResult(f"Link copied: {last}", ok=True, clipboard=last)
    return ScriptResult(last or f"{name} done", ok=True)


# ---------------------------------------------------------------------------
# KDE Connect ("Send to")
# ---------------------------------------------------------------------------


def kdeconnect_available() -> bool:
    return shutil.which("kdeconnect-cli") is not None


def parse_kdeconnect_devices(output: str) -> list[tuple[str, str]]:
    """Parse ``kdeconnect-cli -a --id-name-only`` → [(id, name), …]."""
    devices = []
    for line in output.splitlines():
        line = line.strip()
        if not line or line.startswith("-") or " " not in line:
            continue
        dev_id, name = line.split(" ", 1)
        devices.append((dev_id, name.strip()))
    return devices


def kdeconnect_devices() -> list[tuple[str, str]]:
    try:
        out = subprocess.run(
            ["kdeconnect-cli", "-a", "--id-name-only"],
            capture_output=True, text=True, timeout=10,
        ).stdout
    except (OSError, subprocess.TimeoutExpired):
        return []
    return parse_kdeconnect_devices(out)


def kdeconnect_share(device_id: str, files: list[str]) -> tuple[int, str]:
    errors = []
    for f in files:
        p = subprocess.run(
            ["kdeconnect-cli", "-d", device_id, "--share", f],
            capture_output=True, text=True,
        )
        if p.returncode != 0:
            errors.append((p.stderr or p.stdout).strip() or f"code {p.returncode}")
    return (1, errors[0]) if errors else (0, "")


# ---------------------------------------------------------------------------
# Screenshots
# ---------------------------------------------------------------------------

# Screenshot tools name files in the desktop's language, so German names stay in here.
_SCREENSHOT_NAME = re.compile(r"(screenshot|bildschirmfoto|bildschirmaufnahme|scrot|spectacle|flameshot)", re.I)


def screenshot_dir_candidates(pictures: str) -> list[str]:
    """Where Linux screenshot tools usually save (best first)."""
    return [
        os.path.join(pictures, "Screenshots"),       # GNOME ≥ 42, newer Spectacle
        os.path.join(pictures, "Bildschirmfotos"),   # German-localised variants
        pictures,                                     # Spectacle / xfce4-screenshooter default
    ]


def pick_screenshot_dir(configured: Optional[str], pictures: str) -> str:
    if configured:
        return os.path.expanduser(configured)
    for c in screenshot_dir_candidates(pictures):
        if os.path.isdir(c):
            return c
    return pictures


def looks_like_screenshot(directory: str, filename: str) -> bool:
    """A new image in a dedicated screenshot folder → yes. In general folders
    (e.g. ~/Pictures) only if the name looks like a screenshot."""
    if filename.startswith(".") or filename.endswith((".part", ".tmp", "~")):
        return False
    if Path(filename).suffix.lower() not in IMAGE_EXTS:
        return False
    base = os.path.basename(os.path.normpath(directory)).lower()
    if "screenshot" in base or "bildschirmfoto" in base:
        return True
    return bool(_SCREENSHOT_NAME.search(filename))


def is_image(path: str | Path) -> bool:
    return Path(path).suffix.lower() in IMAGE_EXTS


# ---------------------------------------------------------------------------
# Updates (GitHub releases)
# ---------------------------------------------------------------------------

UPDATE_REPO = "corusm/ablage"
UPDATE_ASSET = "Ablage-Linux.tar.gz"
LATEST_URL = f"https://api.github.com/repos/{UPDATE_REPO}/releases/latest"
RELEASES_PAGE = f"https://github.com/{UPDATE_REPO}/releases/latest"


@dataclass
class Release:
    version: str
    url: str   # download URL of the Linux tarball
    page: str  # release notes


def parse_release(data: dict) -> Optional[Release]:
    """Pick version and Linux tarball out of a GitHub "latest release" response."""
    try:
        tag = str(data["tag_name"])
        page = str(data.get("html_url") or RELEASES_PAGE)
        url = next(a["browser_download_url"] for a in data.get("assets", [])
                   if a.get("name") == UPDATE_ASSET)
    except (KeyError, TypeError, StopIteration):
        return None
    if not str(url).startswith("https://"):
        return None
    return Release(version=tag[1:] if tag.startswith("v") else tag, url=str(url), page=page)


def _version_tuple(v: str) -> tuple[int, ...]:
    return tuple(int(x) if x.isdigit() else 0 for x in v.split("."))


def is_newer(a: str, b: str) -> bool:
    """Is version ``a`` newer than ``b``? ("1.10.0" > "1.9.3")"""
    ta, tb = _version_tuple(a), _version_tuple(b)
    n = max(len(ta), len(tb))
    return ta + (0,) * (n - len(ta)) > tb + (0,) * (n - len(tb))


def fetch_latest(current: str, timeout: float = 20) -> Optional[Release]:
    import urllib.request
    req = urllib.request.Request(LATEST_URL, headers={
        "Accept": "application/vnd.github+json", "User-Agent": f"Ablage/{current}"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return parse_release(json.loads(r.read().decode("utf-8")))


def download(url: str, dest: Path, timeout: float = 60) -> Path:
    import urllib.request
    req = urllib.request.Request(url, headers={"User-Agent": "Ablage"})
    with urllib.request.urlopen(req, timeout=timeout) as r, open(dest, "wb") as f:
        shutil.copyfileobj(r, f)
    return dest


def unpack_update(tarball: Path, into: Path, expected_version: str) -> Path:
    """Extract the release tarball safely and check it is Ablage ``expected_version``.

    Returns the folder containing install.sh. Raises ValueError otherwise.
    """
    import tarfile
    into = Path(into).resolve()
    with tarfile.open(tarball, "r:gz") as tf:
        for m in tf.getmembers():
            target = (into / m.name).resolve()
            if not (m.isfile() or m.isdir()) or (into not in target.parents and target != into):
                raise ValueError(f"Unexpected entry in update: {m.name}")
        if hasattr(tarfile, "data_filter"):
            tf.extractall(into, filter="data")
        else:  # pragma: no cover – Python without extraction filters
            tf.extractall(into)
    src = into / "Ablage-Linux"
    init = src / "ablage" / "__init__.py"
    if not (src / "install.sh").is_file() or not init.is_file():
        raise ValueError("The download isn't an Ablage release")
    m = re.search(r'__version__\s*=\s*"([^"]+)"', init.read_text(encoding="utf-8"))
    if not m or m.group(1) != expected_version:
        raise ValueError("The download isn't the expected Ablage version")
    return src


def run_installer(src: Path) -> tuple[int, str]:
    p = subprocess.run(["sh", str(Path(src) / "install.sh")], cwd=src,
                       capture_output=True, text=True, timeout=120)
    return p.returncode, (p.stdout + p.stderr).strip()


# ---------------------------------------------------------------------------
# Opening the panel when a file is dragged to the tray (X11)
# ---------------------------------------------------------------------------

Rect = tuple[int, int, int, int]  # x, y, width, height


def tray_zone(monitor: Rect, workarea: Rect) -> Optional[Rect]:
    """The right half of the panel bar holding the tray, or None without a bar.

    The bar is the strip of the monitor that the work area leaves out at the top
    (GNOME, Ubuntu) or at the bottom (KDE, Cinnamon, Xfce …).
    """
    mx, my, mw, mh = monitor
    wx, wy, ww, wh = workarea
    half = mx + mw // 2
    top = wy - my
    bottom = (my + mh) - (wy + wh)
    if top >= bottom and top > 0:
        return (half, my, mx + mw - half, top)
    if bottom > 0:
        return (half, wy + wh, mx + mw - half, bottom)
    return None


def in_rect(r: Optional[Rect], x: int, y: int) -> bool:
    return r is not None and r[0] <= x < r[0] + r[2] and r[1] <= y < r[1] + r[3]
