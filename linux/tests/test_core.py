"""Tests for the GTK-free core logic.  Run:  python3 -m unittest discover -s tests"""

import json
import os
import stat
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ablage import core  # noqa: E402

try:
    from PIL import Image
except ImportError:  # pragma: no cover
    Image = None


class TmpCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def touch(self, rel, text="x"):
        p = self.tmp / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
        return p


class UniquePathTests(TmpCase):
    def test_free_name_unchanged(self):
        self.assertEqual(core.unique_path(self.tmp / "a.txt"), self.tmp / "a.txt")

    def test_counts_up(self):
        self.touch("a.txt")
        self.assertEqual(core.unique_path(self.tmp / "a.txt").name, "a 2.txt")
        self.touch("a 2.txt")
        self.assertEqual(core.unique_path(self.tmp / "a.txt").name, "a 3.txt")

    def test_no_extension_and_folders(self):
        self.touch("README")
        self.assertEqual(core.unique_path(self.tmp / "README").name, "README 2")
        (self.tmp / "v1.2").mkdir()
        self.assertEqual(core.unique_path(self.tmp / "v1.2").name, "v1.2 2")


class TransferTests(TmpCase):
    def setUp(self):
        super().setUp()
        self.dest = self.tmp / "Target"
        self.dest.mkdir()

    def test_move(self):
        a = self.touch("src/a.txt", "A")
        res = core.transfer([a], self.dest, copy=False)
        self.assertFalse(a.exists())
        self.assertEqual((self.dest / "a.txt").read_text(), "A")
        self.assertEqual(res.moved_sources, [a])
        self.assertEqual(core.transfer_message(res, "Target", False), ("1 file(s) moved to Target", True))

    def test_copy_keeps_original(self):
        a = self.touch("src/a.txt", "A")
        res = core.transfer([a], self.dest, copy=True)
        self.assertTrue(a.exists())
        self.assertEqual((self.dest / "a.txt").read_text(), "A")
        self.assertEqual(res.moved_sources, [])
        self.assertEqual(core.transfer_message(res, "Target", True), ("1 file(s) copied to Target", True))

    def test_name_conflict(self):
        self.touch("Target/a.txt", "alt")
        a = self.touch("src/a.txt", "neu")
        core.transfer([a], self.dest, copy=False)
        self.assertEqual((self.dest / "a.txt").read_text(), "alt")
        self.assertEqual((self.dest / "a 2.txt").read_text(), "neu")

    def test_folder_copy_and_move(self):
        self.touch("src/Ordner/x/y.txt", "Y")
        res = core.transfer([self.tmp / "src/Ordner"], self.dest, copy=True)
        self.assertEqual((self.dest / "Ordner/x/y.txt").read_text(), "Y")
        res = core.transfer([self.tmp / "src/Ordner"], self.dest, copy=False)
        self.assertEqual(res.done, [self.dest / "Ordner 2"])
        self.assertFalse((self.tmp / "src/Ordner").exists())

    def test_already_in_folder_is_skipped(self):
        a = self.touch("Target/a.txt")
        res = core.transfer([a], self.dest, copy=False)
        self.assertEqual(res.skipped, 1)
        self.assertTrue(a.exists())
        self.assertFalse((self.dest / "a 2.txt").exists())
        self.assertEqual(core.transfer_message(res, "Target", False), ("Already in Target", False))

    def test_folder_into_itself_fails(self):
        res = core.transfer([self.tmp], self.dest, copy=False)
        self.assertEqual(len(res.errors), 1)
        self.assertTrue(self.dest.exists())

    def test_missing_source_and_partial_errors(self):
        a = self.touch("src/a.txt")
        res = core.transfer([self.tmp / "gibtsnicht.txt", a], self.dest, copy=False)
        self.assertEqual(len(res.errors), 1)
        self.assertEqual(len(res.done), 1)
        msg, close = core.transfer_message(res, "Target", False)
        self.assertTrue(msg.startswith("Error:"))
        self.assertFalse(close)

    def test_missing_target_folder(self):
        a = self.touch("src/a.txt")
        res = core.transfer([a], self.tmp / "weg", copy=False)
        self.assertTrue(res.errors)
        self.assertTrue(a.exists())

    def test_symlink_copied_as_link(self):
        a = self.touch("src/a.txt")
        link = self.tmp / "src/link"
        link.symlink_to(a)
        core.transfer([link], self.dest, copy=True)
        self.assertTrue((self.dest / "link").is_symlink())


class ZipTests(TmpCase):
    def names(self, z):
        with zipfile.ZipFile(z) as zf:
            return sorted(zf.namelist())

    def test_single_file(self):
        a = self.touch("a.txt", "A")
        z = core.make_zip([a])
        self.assertEqual(z, self.tmp / "a.txt.zip")
        self.assertEqual(self.names(z), ["a.txt"])
        with zipfile.ZipFile(z) as zf:
            self.assertEqual(zf.read("a.txt"), b"A")

    def test_single_folder_keeps_parent(self):
        self.touch("Projekt/x.txt")
        self.touch("Projekt/sub/y.txt")
        (self.tmp / "Projekt/leer").mkdir()
        z = core.make_zip([self.tmp / "Projekt"])
        self.assertEqual(z.name, "Projekt.zip")
        self.assertEqual(self.names(z), ["Projekt/", "Projekt/leer/", "Projekt/sub/", "Projekt/sub/y.txt", "Projekt/x.txt"])

    def test_multiple_and_conflicts(self):
        a = self.touch("a.txt")
        b = self.touch("b.txt")
        other = self.touch("anders/a.txt")
        self.touch("Archive.zip")
        z = core.make_zip([a, b, other])
        self.assertEqual(z.name, "Archive 2.zip")
        self.assertEqual(self.names(z), ["a 2.txt", "a.txt", "b.txt"])

    def test_error_leaves_no_half_archive(self):
        a = self.touch("a.txt")
        with self.assertRaises(OSError):
            core.make_zip([a, self.tmp / "fehlt.txt"])
        self.assertFalse((self.tmp / "Archive.zip").exists())

    def test_empty(self):
        with self.assertRaises(ValueError):
            core.make_zip([])


@unittest.skipIf(Image is None, "Pillow not installed")
class ShrinkTests(TmpCase):
    def test_big_png_with_alpha(self):
        src = self.tmp / "Foto.png"
        Image.new("RGBA", (4000, 2000), (255, 0, 0, 128)).save(src)
        out = core.shrink_image(src)
        self.assertEqual(out, self.tmp / "Foto-small.jpg")
        with Image.open(out) as im:
            self.assertEqual(im.format, "JPEG")
            self.assertEqual(im.size, (1600, 800))
            self.assertEqual(im.mode, "RGB")

    def test_portrait_and_no_upscale(self):
        big = self.tmp / "hoch.jpg"
        Image.new("RGB", (1000, 3200)).save(big)
        small = self.tmp / "klein.jpg"
        Image.new("RGB", (300, 200)).save(small)
        with Image.open(core.shrink_image(big)) as im:
            self.assertEqual(im.size, (500, 1600))
        with Image.open(core.shrink_image(small)) as im:
            self.assertEqual(im.size, (300, 200))

    def test_exif_rotation_applied(self):
        src = self.tmp / "gedreht.jpg"
        exif = Image.Exif()
        exif[0x0112] = 6  # rotate 90° clockwise
        Image.new("RGB", (2000, 1000)).save(src, exif=exif)
        with Image.open(core.shrink_image(src)) as im:
            self.assertEqual(im.size, (800, 1600))

    def test_conflict_and_non_images(self):
        src = self.tmp / "b.png"
        Image.new("RGB", (10, 10)).save(src)
        self.touch("b-small.jpg")
        txt = self.touch("notiz.txt")
        (self.tmp / "ordner").mkdir()
        out = core.shrink_images([src, txt, self.tmp / "ordner"])
        self.assertEqual([p.name for p in out], ["b-small 2.jpg"])
        self.assertIsNone(core.shrink_image(txt))


class ScriptTests(TmpCase):
    def test_result_last_line(self):
        r = core.script_result(0, "a\nb\n\n", "Test")
        self.assertEqual((r.message, r.ok, r.clipboard), ("b", True, None))

    def test_result_url_to_clipboard(self):
        r = core.script_result(0, "Uploading …\nhttps://example.com/x\n", "Upload")
        self.assertEqual(r.clipboard, "https://example.com/x")
        self.assertEqual(r.message, "Link copied: https://example.com/x")

    def test_result_failure_and_empty(self):
        self.assertEqual(core.script_result(3, "", "S").message, "S failed: code 3")
        self.assertEqual(core.script_result(1, "broken\n", "S").message, "S failed: broken")
        self.assertEqual(core.script_result(0, "", "S").message, "S done")

    def test_run_non_executable_script_with_args(self):
        script = self.touch("s.sh", 'echo "$#:$1"\n')
        code, out = core.run_script(str(script), ["/a b/c.txt"])
        self.assertEqual((code, out.strip()), (0, "1:/a b/c.txt"))

    def test_run_executable_script(self):
        script = self.touch("x.py", "#!/usr/bin/env python3\nimport sys; print(len(sys.argv) - 1)\n")
        script.chmod(script.stat().st_mode | stat.S_IXUSR)
        self.assertEqual(core.script_command(str(script), ["f"]), [str(script), "f"])
        code, out = core.run_script(str(script), ["f", "g"])
        self.assertEqual((code, out.strip()), (0, "2"))

    def test_sample_script_renames(self):
        sample = Path(__file__).resolve().parents[1] / "scripts" / "prepend-date.sh"
        f = self.touch("report.txt")
        code, out = core.run_script(str(sample), [str(f)])
        self.assertEqual(code, 0, out)
        self.assertEqual(out.strip(), "Renamed 1 file(s)")
        self.assertFalse(f.exists())
        self.assertEqual(len(list(self.tmp.glob("????-??-?? report.txt"))), 1)


class ConfigTests(TmpCase):
    def test_defaults_when_missing_or_broken(self):
        d = self.tmp / "Downloads"
        d.mkdir()
        cfg = core.load_config(self.tmp / "nope.json", [str(d), str(self.tmp / "fehlt")])
        self.assertEqual([t.path for t in cfg.targets], [str(d)])
        bad = self.touch("bad.json", "{broken")
        self.assertEqual(len(core.load_config(bad, [str(d)]).targets), 1)

    def test_roundtrip_and_filtering(self):
        d = self.tmp / "Docs"
        d.mkdir()
        cfgfile = self.tmp / "cfg" / "config.json"
        cfg = core.Config(targets=[core.Target("folder", str(d)), core.Target("app", "org.gnome.eog.desktop"),
                                   core.Target("folder", str(self.tmp / "deleted"))],
                          screenshots_to_shelf=True, screenshot_dir="~/Bilder/Shots")
        core.save_config(cfg, cfgfile)
        raw = json.loads(cfgfile.read_text())
        self.assertEqual(len(raw["targets"]), 3)
        loaded = core.load_config(cfgfile)
        self.assertEqual([t.kind for t in loaded.targets], ["folder", "app"])
        self.assertEqual(loaded.targets[0].id, cfg.targets[0].id)
        self.assertTrue(loaded.screenshots_to_shelf)
        self.assertEqual(loaded.screenshot_dir, "~/Bilder/Shots")

    def test_config_path_respects_xdg(self):
        old = os.environ.get("XDG_CONFIG_HOME")
        os.environ["XDG_CONFIG_HOME"] = str(self.tmp)
        try:
            self.assertEqual(core.config_path(), self.tmp / "ablage" / "config.json")
        finally:
            if old is None:
                del os.environ["XDG_CONFIG_HOME"]
            else:
                os.environ["XDG_CONFIG_HOME"] = old

    def test_target_names(self):
        self.assertEqual(core.Target("app", "org.gnome.eog.desktop").name, "org.gnome.eog")
        self.assertEqual(core.Target("script", "/x/Datum-voranstellen.sh").name, "Datum-voranstellen")
        self.assertEqual(core.Target("folder", "/home/u/Downloads/").name, "Downloads")


class MiscTests(TmpCase):
    def test_kdeconnect_parse(self):
        out = "a1b2c3 Pixel 8\nd4e5 Mein Tablet\n\n- 2 devices found\n"
        self.assertEqual(core.parse_kdeconnect_devices(out), [("a1b2c3", "Pixel 8"), ("d4e5", "Mein Tablet")])

    def test_screenshot_detection(self):
        shots = "/home/u/Bilder/Screenshots"
        self.assertTrue(core.looks_like_screenshot(shots, "Bild.png"))
        self.assertFalse(core.looks_like_screenshot(shots, ".tmp123.png"))
        self.assertFalse(core.looks_like_screenshot(shots, "notiz.txt"))
        pics = "/home/u/Bilder"
        self.assertTrue(core.looks_like_screenshot(pics, "Bildschirmfoto vom 2026-12-05 10-00-00.png"))
        self.assertTrue(core.looks_like_screenshot(pics, "Screenshot_20261205_100000.png"))
        self.assertFalse(core.looks_like_screenshot(pics, "Urlaub.jpg"))

    def test_pick_screenshot_dir(self):
        pics = self.tmp / "Bilder"
        pics.mkdir()
        self.assertEqual(core.pick_screenshot_dir(None, str(pics)), str(pics))
        (pics / "Screenshots").mkdir()
        self.assertEqual(core.pick_screenshot_dir(None, str(pics)), str(pics / "Screenshots"))
        self.assertEqual(core.pick_screenshot_dir("/x/y", str(pics)), "/x/y")


class ConvertMenuTests(unittest.TestCase):
    def labels(self, entries):
        return [e.label for e in entries]

    def test_image_menu_skips_own_format(self):
        files, entries = core.convert_menu(["/x/a.jpg", "/x/b.png"], has_ffmpeg=False)
        self.assertEqual(files, ["/x/a.jpg", "/x/b.png"])
        self.assertEqual(self.labels(entries), ["Convert to …", "PNG", "WEBP", "TIFF", "-", "PDF (all images in one)"])
        self.assertIsNone(entries[0].action)
        self.assertEqual(entries[1].action, ("image", "PNG"))
        self.assertEqual(entries[-1].action, ("pdf",))
        _, single = core.convert_menu(["/x/a.PNG"], has_ffmpeg=False)
        self.assertEqual(self.labels(single), ["Convert to …", "JPEG", "WEBP", "TIFF", "-", "PDF"])

    def test_mixed_files_header(self):
        files, entries = core.convert_menu(["/x/a.mp4", "/x/b.txt", "/x/c.mov", "/x/d.mp3"], True)
        self.assertEqual(files, ["/x/a.mp4", "/x/c.mov"])
        self.assertEqual(entries[0], core.MenuEntry("Only 2 of 4 files match"))

    def test_video_menu(self):
        _, entries = core.convert_menu(["/x/a.mp4"], True)
        self.assertEqual(self.labels(entries), [
            "Convert to …", "MP4 720p (smaller)", "WebM (VP9)", "MKV (no re-encoding)", "GIF (animated)",
            "-", "Audio only → MP3", "Audio only → M4A"])
        _, entries = core.convert_menu(["/x/a.mov"], True)
        self.assertEqual(entries[1], core.MenuEntry("MP4 (H.264)", ("ffmpeg", "mp4")))

    def test_audio_menu(self):
        _, entries = core.convert_menu(["/x/song.mp3"], True)
        self.assertEqual(self.labels(entries), ["Convert to …", "M4A (AAC)", "FLAC", "WAV", "OGG (Vorbis)", "OPUS"])

    def test_without_ffmpeg(self):
        for name in ("/x/a.mkv", "/x/a.wav"):
            files, entries = core.convert_menu([name], has_ffmpeg=False)
            self.assertEqual(len(files), 1)
            self.assertEqual(entries, [core.MenuEntry("Convert to …"), core.MenuEntry(core.FFMPEG_MISSING)])

    def test_unsupported_and_empty(self):
        files, entries = core.convert_menu(["/x/notes.txt", "/x/a.png"], True)
        self.assertEqual(files, [])
        self.assertEqual(self.labels(entries), ["Can't convert this format (yet)"])
        self.assertEqual(core.convert_menu([], True), ([], []))

    def test_categories(self):
        self.assertEqual([core.file_category(f) for f in ("a.HEIC", "b.webm", "c.opus", "d.pdf")],
                         ["image", "video", "audio", "other"])

    def test_messages(self):
        self.assertEqual(core.convert_message([Path("a"), Path("b")], None), ("2 file(s) created", True))
        self.assertEqual(core.convert_message([Path("a")], "boom"), ("1 file(s) created · Error: boom", False))
        self.assertEqual(core.convert_message([], "boom"), ("Failed: boom", False))
        self.assertEqual(core.convert_message([], None), ("Failed", False))


class FFmpegCommandTests(TmpCase):
    def cmd(self, name, key):
        src = self.touch(name)
        cmd, out = core.ffmpeg_command(src, key)
        self.assertEqual(cmd[:8], ["ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error", "-n", "-i", str(src)])
        self.assertEqual(cmd[-1], str(out))
        return cmd[8:-1], out

    def test_mp4(self):
        args, out = self.cmd("clip.mov", "mp4")
        self.assertEqual(out.name, "clip.mp4")
        for flag in (["-c:v", "libx264"], ["-crf", "23"], ["-preset", "medium"], ["-c:a", "aac"],
                     ["-movflags", "+faststart"]):
            i = args.index(flag[0])
            self.assertEqual(args[i + 1], flag[1])

    def test_mp4_720p_and_conflict(self):
        self.touch("clip-720p.mp4")
        args, out = self.cmd("clip.mp4", "mp4-720p")
        self.assertEqual(out.name, "clip-720p 2.mp4")
        self.assertEqual(args[:2], ["-vf", "scale=-2:720"])
        self.assertIn("libx264", args)

    def test_webm_mkv_gif(self):
        args, out = self.cmd("a.mp4", "webm")
        self.assertEqual((out.name, args[args.index("-c:v") + 1], args[args.index("-c:a") + 1]),
                         ("a.webm", "libvpx-vp9", "libopus"))
        args, out = self.cmd("b.mp4", "mkv")
        self.assertEqual((out.name, args), ("b.mkv", ["-map", "0", "-c", "copy"]))
        args, out = self.cmd("c.mp4", "gif")
        self.assertEqual(out.name, "c.gif")
        self.assertEqual(args.count("-filter_complex"), 1)
        graph = args[args.index("-filter_complex") + 1]
        self.assertTrue(graph.startswith("fps=12,scale=480:-1"))
        self.assertIn("palettegen", graph)
        self.assertIn("paletteuse", graph)

    def test_audio_presets(self):
        expect = {"mp3": ("libmp3lame", "mp3"), "m4a": ("aac", "m4a"), "flac": ("flac", "flac"),
                  "wav": ("pcm_s16le", "wav"), "ogg": ("libvorbis", "ogg"), "opus": ("libopus", "opus")}
        for key, (codec, ext) in expect.items():
            args, out = self.cmd(f"in-{key}.aiff", key)
            self.assertEqual(out.name, f"in-{key}.{ext}")
            self.assertEqual(args[args.index("-c:a") + 1], codec)
            self.assertIn("-vn", args)
        args, _ = self.cmd("x.wav", "mp3")
        self.assertEqual(args[args.index("-q:a") + 1], "2")
        args, _ = self.cmd("y.wav", "m4a")
        self.assertEqual(args[args.index("-b:a") + 1], "192k")

    def test_audio_from_video(self):
        args, out = self.cmd("film.mkv", "video-mp3")
        self.assertEqual(out.name, "film.mp3")
        self.assertIn("-vn", args)


class FakeFFmpegTests(TmpCase):
    """Runs run_convert with a stand-in ``ffmpeg`` script on PATH (no real ffmpeg needed)."""

    def setUp(self):
        super().setUp()
        bindir = self.tmp / "bin"
        bindir.mkdir()
        fake = bindir / "ffmpeg"
        fake.write_text(
            '#!/bin/sh\n'
            'for last; do :; done\n'
            'case "$last" in *bad*) echo "x" > "$last"; echo "first line" >&2;'
            ' echo "Invalid data found when processing input" >&2; exit 1;; esac\n'
            'echo converted > "$last"\n')
        fake.chmod(0o755)
        self._old_path = os.environ["PATH"]
        os.environ["PATH"] = f"{bindir}{os.pathsep}{self._old_path}"

    def tearDown(self):
        os.environ["PATH"] = self._old_path
        super().tearDown()

    def test_success_and_error(self):
        good = self.touch("good.wav")
        bad = self.touch("bad.wav")
        outs, err = core.run_convert(("ffmpeg", "flac"), [str(good), str(bad)])
        self.assertEqual(outs, [self.tmp / "good.flac"])
        self.assertEqual((self.tmp / "good.flac").read_text().strip(), "converted")
        self.assertEqual(err, "Invalid data found when processing input")
        self.assertFalse((self.tmp / "bad.flac").exists())  # partial output removed

    def test_never_overwrites(self):
        src = self.touch("a.wav")
        self.touch("a.mp3", "original")
        outs, err = core.run_convert(("ffmpeg", "mp3"), [str(src)])
        self.assertIsNone(err)
        self.assertEqual(outs[0].name, "a 2.mp3")
        self.assertEqual((self.tmp / "a.mp3").read_text(), "original")


@unittest.skipIf(Image is None, "Pillow not installed")
class ImageConvertTests(TmpCase):
    def test_png_alpha_to_jpeg_white_background(self):
        src = self.tmp / "logo.png"
        Image.new("RGBA", (20, 10), (0, 0, 0, 0)).save(src)
        outs, err = core.run_convert(("image", "JPEG"), [str(src)])
        self.assertIsNone(err)
        self.assertEqual(outs, [self.tmp / "logo.jpg"])
        with Image.open(outs[0]) as im:
            self.assertEqual((im.format, im.mode), ("JPEG", "RGB"))
            self.assertTrue(all(c > 245 for c in im.getpixel((5, 5))))

    def test_other_formats_and_conflict(self):
        src = self.tmp / "p.jpg"
        Image.new("RGB", (30, 20), (10, 200, 30)).save(src)
        self.touch("p.png")
        for fmt, name in (("PNG", "p 2.png"), ("WEBP", "p.webp"), ("TIFF", "p.tiff")):
            out = core.convert_image(src, fmt)
            self.assertEqual(out.name, name)
            with Image.open(out) as im:
                self.assertEqual((im.format, im.size), (fmt, (30, 20)))

    def test_palette_gif_to_png(self):
        src = self.tmp / "anim.gif"
        Image.new("P", (8, 8)).save(src)
        self.assertEqual(core.convert_image(src, "PNG").name, "anim.png")

    def test_images_to_pdf(self):
        a, b = self.tmp / "a.png", self.tmp / "b.jpg"
        Image.new("RGBA", (40, 30), (255, 0, 0, 100)).save(a)
        Image.new("RGB", (30, 40)).save(b)
        outs, err = core.run_convert(("pdf",), [str(a), str(b)])
        self.assertIsNone(err)
        self.assertEqual(outs, [self.tmp / "Images.pdf"])
        data = outs[0].read_bytes()
        self.assertTrue(data.startswith(b"%PDF"))
        self.assertEqual(data.count(b"/Type /Page\n") + data.count(b"/Type /Page "), 2)
        single, _ = core.run_convert(("pdf",), [str(a)])
        self.assertEqual(single[0].name, "a.pdf")

    def test_unreadable_image_reports_error(self):
        txt = self.touch("fake.png", "not an image")
        outs, err = core.run_convert(("image", "JPEG"), [str(txt)])
        self.assertEqual(outs, [])
        self.assertTrue(err)
        self.assertFalse((self.tmp / "fake.jpg").exists())


if __name__ == "__main__":
    unittest.main()


class UpdateTests(TmpCase):
    def test_is_newer(self):
        self.assertTrue(core.is_newer("1.3.0", "1.2.2"))
        self.assertTrue(core.is_newer("1.10.0", "1.9.3"))
        self.assertTrue(core.is_newer("1.2.2.1", "1.2.2"))
        self.assertFalse(core.is_newer("1.2.2", "1.2.2"))
        self.assertFalse(core.is_newer("1.2", "1.2.0"))
        self.assertFalse(core.is_newer("1.2.1", "1.2.2"))

    def test_parse_release(self):
        data = {"tag_name": "v1.3.0", "html_url": "https://github.com/x/y/releases/tag/v1.3.0",
                "assets": [{"name": "Ablage-macOS.zip", "browser_download_url": "https://a/mac.zip"},
                           {"name": "Ablage-Linux.tar.gz", "browser_download_url": "https://a/linux.tgz"}]}
        r = core.parse_release(data)
        self.assertEqual((r.version, r.url), ("1.3.0", "https://a/linux.tgz"))
        self.assertIsNone(core.parse_release({"tag_name": "v1", "assets": []}))
        data["assets"][1]["browser_download_url"] = "http://a/linux.tgz"
        self.assertIsNone(core.parse_release(data))

    def _tarball(self, version="1.3.0", extra=None):
        import tarfile
        src = self.tmp / "src" / "Ablage-Linux"
        (src / "ablage").mkdir(parents=True)
        (src / "install.sh").write_text("#!/bin/sh\n")
        (src / "ablage" / "__init__.py").write_text(f'__version__ = "{version}"\n')
        out = self.tmp / "u.tar.gz"
        with tarfile.open(out, "w:gz") as tf:
            tf.add(src, arcname="Ablage-Linux")
            if extra:
                extra(tf)
        return out

    def test_unpack_ok(self):
        dest = self.tmp / "x"; dest.mkdir()
        src = core.unpack_update(self._tarball(), dest, "1.3.0")
        self.assertTrue((src / "install.sh").is_file())

    def test_unpack_wrong_version(self):
        dest = self.tmp / "x"; dest.mkdir()
        with self.assertRaises(ValueError):
            core.unpack_update(self._tarball("1.2.0"), dest, "1.3.0")

    def test_unpack_rejects_path_escape(self):
        import io
        import tarfile

        def evil(tf):
            info = tarfile.TarInfo("../evil.txt"); info.size = 1
            tf.addfile(info, io.BytesIO(b"x"))
        dest = self.tmp / "x"; dest.mkdir()
        with self.assertRaises(ValueError):
            core.unpack_update(self._tarball(extra=evil), dest, "1.3.0")
        self.assertFalse((self.tmp / "evil.txt").exists())

    def test_unpack_rejects_symlink(self):
        import tarfile

        def link(tf):
            info = tarfile.TarInfo("Ablage-Linux/link"); info.type = tarfile.SYMTYPE; info.linkname = "/etc"
            tf.addfile(info)
        dest = self.tmp / "x"; dest.mkdir()
        with self.assertRaises(ValueError):
            core.unpack_update(self._tarball(extra=link), dest, "1.3.0")

    def test_config_keeps_auto_update(self):
        cfg = core.Config(auto_update=True)
        core.save_config(cfg, self.tmp / "c.json")
        self.assertTrue(core.load_config(self.tmp / "c.json").auto_update)


class TileOrderTests(TmpCase):
    def test_saved_order_first_new_tiles_last(self):
        self.assertEqual(core.ordered_tile_ids(["a", "b", "c", "d"], ["c", "gone", "a"]), ["c", "a", "b", "d"])

    def test_move_forward_and_back(self):
        ids = ["a", "b", "c", "d"]
        self.assertEqual(core.move_tile(ids, "a", "c"), ["b", "c", "a", "d"])
        self.assertEqual(core.move_tile(ids, "d", "b"), ["a", "d", "b", "c"])
        self.assertEqual(core.move_tile(ids, "a", "a"), ids)
        self.assertEqual(core.move_tile(ids, "x", "a"), ids)

    def test_config_keeps_order(self):
        core.save_config(core.Config(tile_order=["zip", "convert"]), self.tmp / "c.json")
        self.assertEqual(core.load_config(self.tmp / "c.json").tile_order, ["zip", "convert"])


class ShelfStoreTests(TmpCase):
    def test_round_trip_drops_missing_files(self):
        a = self.touch("a.txt")
        store = self.tmp / "state" / "shelf.json"
        core.save_shelf([str(a), str(self.tmp / "gone.txt")], store)
        self.assertEqual(core.load_shelf(store), [str(a)])

    def test_broken_or_missing_file(self):
        self.assertEqual(core.load_shelf(self.tmp / "nope.json"), [])
        bad = self.touch("bad.json", "{not json")
        self.assertEqual(core.load_shelf(bad), [])
        self.assertEqual(core.load_shelf(self.touch("obj.json", '{"a": 1}')), [])


class TrayZoneTests(unittest.TestCase):
    def test_top_bar(self):
        z = core.tray_zone((0, 0, 2560, 1440), (66, 32, 2494, 1408))  # GNOME: top bar, dock left
        self.assertEqual(z, (1280, 0, 1280, 32))
        self.assertTrue(core.in_rect(z, 1939, 20))      # where the tray icon was in testing
        self.assertFalse(core.in_rect(z, 600, 20))      # left half: Activities / hot corner
        self.assertFalse(core.in_rect(z, 1939, 40))     # below the bar

    def test_bottom_bar_and_second_monitor(self):
        z = core.tray_zone((1920, 0, 1920, 1080), (1920, 0, 1920, 1036))
        self.assertEqual(z, (2880, 1036, 960, 44))

    def test_no_bar(self):
        self.assertIsNone(core.tray_zone((0, 0, 800, 600), (0, 0, 800, 600)))
        self.assertFalse(core.in_rect(None, 1, 1))
