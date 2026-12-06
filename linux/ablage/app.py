"""Ablage – GTK 3 UI (tray icon, tile window, shelf, screenshot popup).

On Linux, tray icons usually can't accept drops. So the tray icon (or
``ablage --toggle`` bound to a keyboard shortcut) opens a floating window whose
tiles you drop files on. On X11, dragging a file onto the panel bar next to the
tray icon opens that window too (see ``DragOpener``).
"""

from __future__ import annotations

import os
import sys
import threading
from pathlib import Path
from urllib.parse import unquote, urlparse

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
gi.require_version("Pango", "1.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk, Pango  # noqa: E402

from . import __version__, core, style  # noqa: E402

APP_ID = "de.local.Ablage"
HERE = Path(__file__).resolve().parent
ICON_DIRS = [HERE.parent / "data" / "icons", HERE / "icons"]

# Tray: Ayatana (Debian/Ubuntu) or classic AppIndicator3 (Fedora …), else Gtk.StatusIcon.
AppIndicator = None
for _name in ("AyatanaAppIndicator3", "AppIndicator3"):
    try:
        gi.require_version(_name, "0.1")
        AppIndicator = __import__("gi.repository." + _name, fromlist=[_name])
        break
    except (ValueError, ImportError):
        continue

# Drawing the badges needs pycairo (Debian/Ubuntu: python3-gi-cairo). Without it the
# tiles fall back to plain theme icons.
try:
    gi.require_foreign("cairo")
    HAVE_CAIRO = True
except (ImportError, ValueError):
    HAVE_CAIRO = False

LOGO = next((d / "ablage.svg" for d in ICON_DIRS if (d / "ablage.svg").exists()), None)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def uris_to_paths(uris) -> list[str]:
    out = []
    for u in uris or []:
        u = u.strip()
        if not u or u.startswith("#"):
            continue
        if u.startswith("file://"):
            out.append(Gio.File.new_for_uri(u).get_path() or unquote(urlparse(u).path))
        elif u.startswith("/"):
            out.append(u)
    return [p for p in out if p]


def icon_for_path(path: str, size: int) -> GdkPixbuf.Pixbuf | None:
    theme = Gtk.IconTheme.get_default()
    try:
        info = Gio.File.new_for_path(path).query_info("standard::icon", Gio.FileQueryInfoFlags.NONE, None)
        gicon = info.get_icon()
        if gicon:
            ii = theme.lookup_by_gicon(gicon, size, Gtk.IconLookupFlags.FORCE_SIZE)
            if ii:
                return ii.load_icon()
    except GLib.Error:
        pass
    return named_icon("text-x-generic", size)


def named_icon(name: str, size: int) -> GdkPixbuf.Pixbuf | None:
    try:
        return Gtk.IconTheme.get_default().load_icon(name, size, Gtk.IconLookupFlags.FORCE_SIZE)
    except GLib.Error:
        return None


def render_scale() -> int:
    """Pixel density for custom drawings: at least 2× so they stay crisp on HiDPI."""
    display = Gdk.Display.get_default()
    mon = display.get_monitor(0) if display and display.get_n_monitors() else None
    return max(2, mon.get_scale_factor() if mon else 1)


def badge_image(kind: str) -> Gtk.Image | None:
    if not HAVE_CAIRO:
        return None
    try:
        return Gtk.Image.new_from_surface(style.render_badge(kind, scale=render_scale()))
    except Exception as e:  # noqa: BLE001 – fall back to theme icons
        print("Badge drawing failed:", e, file=sys.stderr)
        return None


def logo_image(size: int) -> Gtk.Image:
    """The app logo from data/icons/ablage.svg, sharp at any scale."""
    if LOGO is not None:
        scale = render_scale()
        try:
            pb = GdkPixbuf.Pixbuf.new_from_file_at_scale(str(LOGO), size * scale, size * scale, True)
            return Gtk.Image.new_from_surface(Gdk.cairo_surface_create_from_pixbuf(pb, scale, None))
        except (GLib.Error, TypeError):
            pass
    img = Gtk.Image.new_from_icon_name("ablage", Gtk.IconSize.LARGE_TOOLBAR)
    img.set_pixel_size(size)
    return img


def first_icon(names, size: int) -> GdkPixbuf.Pixbuf | None:
    """First icon from ``names`` that the current icon theme knows."""
    if isinstance(names, str):
        names = (names,)
    for n in (*names, "application-x-executable"):
        pb = named_icon(n, size)
        if pb is not None:
            return pb
    return None


def thumbnail_for_path(path: str, w: int, h: int) -> GdkPixbuf.Pixbuf | None:
    """Thumbnail: images directly, else the desktop's thumbnail cache, else the file icon."""
    if core.is_image(path):
        try:
            return GdkPixbuf.Pixbuf.new_from_file_at_scale(path, w, h, True)
        except GLib.Error:
            pass
    try:
        info = Gio.File.new_for_path(path).query_info("thumbnail::path", Gio.FileQueryInfoFlags.NONE, None)
        tp = info.get_attribute_byte_string("thumbnail::path")
        if tp and os.path.exists(tp):
            return GdkPixbuf.Pixbuf.new_from_file_at_scale(tp, w, h, True)
    except GLib.Error:
        pass
    return icon_for_path(path, min(w, h))


def app_info_for(target: core.Target) -> Gio.DesktopAppInfo | None:
    try:
        if target.path.startswith("/"):
            return Gio.DesktopAppInfo.new_from_filename(target.path)
        return Gio.DesktopAppInfo.new(target.path)
    except (TypeError, GLib.Error):
        return None


def set_clipboard(text: str) -> None:
    cb = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
    cb.set_text(text, -1)
    cb.store()


def open_path(path: str) -> None:
    try:
        Gio.AppInfo.launch_default_for_uri(Gio.File.new_for_path(path).get_uri(), None)
    except GLib.Error as e:
        print("Open failed:", e, file=sys.stderr)


def show_in_file_manager(path: str) -> None:
    """Select the file in the file manager (FileManager1 via D-Bus), else open its folder."""
    uri = Gio.File.new_for_path(path).get_uri()
    try:
        bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        bus.call_sync(
            "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
            "org.freedesktop.FileManager1", "ShowItems",
            GLib.Variant("(ass)", ([uri], "")), None, Gio.DBusCallFlags.NONE, 2000, None,
        )
    except GLib.Error:
        open_path(os.path.dirname(path))


def run_in_thread(fn, done):
    """Run ``fn()`` in the background, then ``done(result)`` on the GTK main thread."""
    def worker():
        try:
            res = fn()
        except Exception as e:  # noqa: BLE001 – errors go to the status line
            res = e
        GLib.idle_add(lambda: (done(res), False)[1])
    threading.Thread(target=worker, daemon=True).start()


TILE_TARGET = "application/x-ablage-tile"


def make_drop_target(widget: Gtk.Widget, on_files, hover_widget: Gtk.Widget | None = None,
                     on_tile=None):
    """Make ``widget`` a drop target for files (text/uri-list).

    We only offer COPY and call ``drag_finish(delete=False)`` ourselves, so the
    file manager never deletes anything; Ablage does any moving itself.
    With ``on_tile``, another tile can be dropped here too (to sort tiles).
    """
    hover_widget = hover_widget or widget
    widget.drag_dest_set(Gtk.DestDefaults.MOTION, [], Gdk.DragAction.COPY)
    widget.drag_dest_add_uri_targets()
    if on_tile is not None:
        widget.drag_dest_get_target_list().add(
            Gdk.Atom.intern(TILE_TARGET, False), Gtk.TargetFlags.SAME_APP, 99)
    ctx = hover_widget.get_style_context()

    def on_motion(w, context, x, y, time):
        ctx.add_class("hover")
        return False

    def on_leave(w, context, time):
        ctx.remove_class("hover")

    def on_drop(w, context, x, y, time):
        target = w.drag_dest_find_target(context, None)
        if target is None:
            return False
        w.drag_get_data(context, target, time)
        return True

    def on_received(w, context, x, y, data, info, time):
        ctx.remove_class("hover")
        if info == 99 and on_tile is not None:
            raw = data.get_data()
            Gtk.drag_finish(context, bool(raw), False, time)
            if raw:
                on_tile(bytes(raw).decode("utf-8"))
            return
        paths = uris_to_paths(data.get_uris())
        Gtk.drag_finish(context, bool(paths), False, time)
        if paths:
            on_files(paths, copy_modifier_pressed())

    widget.connect("drag-motion", on_motion)
    widget.connect("drag-leave", on_leave)
    widget.connect("drag-drop", on_drop)
    widget.connect("drag-data-received", on_received)


def copy_modifier_pressed() -> bool:
    """Ctrl or Alt held? (Reliable on X11; on Wayland it depends on the compositor.)"""
    display = Gdk.Display.get_default()
    if display is None:
        return False
    state = Gdk.Keymap.get_for_display(display).get_modifier_state()
    return bool(state & (Gdk.ModifierType.CONTROL_MASK | Gdk.ModifierType.MOD1_MASK))


def make_drag_source(widget: Gtk.Widget, path: str, pixbuf: GdkPixbuf.Pixbuf | None):
    """Let a file be dragged out of Ablage (text/uri-list)."""
    widget.drag_source_set(Gdk.ModifierType.BUTTON1_MASK, [], Gdk.DragAction.COPY)
    widget.drag_source_add_uri_targets()
    uri = Gio.File.new_for_path(path).get_uri()

    def on_begin(w, context):
        if pixbuf is not None:
            Gtk.drag_set_icon_pixbuf(context, pixbuf, pixbuf.get_width() // 2, pixbuf.get_height() // 2)

    def on_get(w, context, data, info, time):
        data.set_uris([uri])

    widget.connect("drag-begin", on_begin)
    widget.connect("drag-data-get", on_get)


# ---------------------------------------------------------------------------
# Widgets
# ---------------------------------------------------------------------------


class Tile(Gtk.EventBox):
    SIZE = (78, 88)

    def __init__(self, title: str, pixbuf=None, icon_name=None, badge: str | None = None,
                 on_drop=None, on_remove=None, tooltip: str | None = None,
                 tile_id: str | None = None, on_reorder=None):
        super().__init__()
        self.tile_id = tile_id
        self.set_visible_window(False)
        self.set_size_request(*self.SIZE)
        self.set_tooltip_text(tooltip or title)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        box.get_style_context().add_class("ablage-tile")
        self.box = box
        # Action tiles get a flat colour badge; folders/apps keep their real icon,
        # centred in the same box so all tiles line up.
        img = badge_image(badge) if badge else None
        if img is None:
            if pixbuf is None:
                pixbuf = first_icon(icon_name or ("folder",), style.BADGE_SIZE)
            img = Gtk.Image.new_from_pixbuf(pixbuf) if pixbuf else Gtk.Image()
        img.set_size_request(style.BADGE_SIZE, style.BADGE_SIZE)
        box.pack_start(img, False, False, 0)
        label = Gtk.Label(label=title)
        label.set_line_wrap(True)
        label.set_lines(2)
        label.set_ellipsize(Pango.EllipsizeMode.END)
        label.set_justify(Gtk.Justification.CENTER)
        label.set_max_width_chars(9)
        box.pack_start(label, False, False, 0)
        self.add(box)
        reorder = None
        if tile_id and on_reorder:
            reorder = lambda other: on_reorder(other, tile_id)  # noqa: E731 – other dropped onto us
            self._make_draggable()
        if on_drop:
            make_drop_target(self, on_drop, hover_widget=box, on_tile=reorder)
        if on_remove:
            self.connect("button-press-event", self._on_button, on_remove)

    def _make_draggable(self):
        """Tiles can be dragged onto each other to change their order."""
        self.drag_source_set(Gdk.ModifierType.BUTTON1_MASK,
                             [Gtk.TargetEntry.new(TILE_TARGET, Gtk.TargetFlags.SAME_APP, 99)],
                             Gdk.DragAction.COPY)

        def on_begin(w, context):
            # Drag image: a picture of the tile itself.
            alloc = self.box.get_allocation()
            if HAVE_CAIRO and alloc.width > 0:
                import cairo
                surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, alloc.width, alloc.height)
                self.box.draw(cairo.Context(surf))
                surf.set_device_offset(-alloc.width / 2, -alloc.height / 2)
                Gtk.drag_set_icon_surface(context, surf)

        def on_get(w, context, data, info, time):
            data.set(Gdk.Atom.intern(TILE_TARGET, False), 8, self.tile_id.encode("utf-8"))

        self.connect("drag-begin", on_begin)
        self.connect("drag-data-get", on_get)

    def _on_button(self, w, event, on_remove):
        if event.button == 3:
            menu = Gtk.Menu()
            item = Gtk.MenuItem(label="Remove")
            item.connect("activate", lambda *_: on_remove())
            menu.append(item)
            menu.show_all()
            menu.popup_at_pointer(event)
            return True
        return False


class ShelfItem(Gtk.EventBox):
    def __init__(self, path: str, on_remove):
        super().__init__()
        self.set_visible_window(False)
        self.set_tooltip_text(path)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3)
        box.get_style_context().add_class("ablage-shelf-item")
        box.set_size_request(68, -1)
        pb = thumbnail_for_path(path, 56, 44)
        box.pack_start(Gtk.Image.new_from_pixbuf(pb) if pb else Gtk.Image(), False, False, 0)
        label = Gtk.Label(label=os.path.basename(path))
        label.set_ellipsize(Pango.EllipsizeMode.MIDDLE)
        label.set_max_width_chars(10)
        box.pack_start(label, False, False, 0)
        self.add(box)
        make_drag_source(self, path, pb)
        self.connect("button-press-event", self._on_button, path, on_remove)

    def _on_button(self, w, event, path, on_remove):
        if event.type == Gdk.EventType._2BUTTON_PRESS and event.button == 1:
            open_path(path)
            return True
        if event.button == 3:
            menu = Gtk.Menu()
            for label, cb in (("Open", lambda *_: open_path(path)),
                              ("Show in File Manager", lambda *_: show_in_file_manager(path)),
                              ("Copy Path", lambda *_: set_clipboard(path)),
                              ("Remove from Shelf", lambda *_: on_remove(path))):
                item = Gtk.MenuItem(label=label)
                item.connect("activate", cb)
                menu.append(item)
            menu.show_all()
            menu.popup_at_pointer(event)
            return True
        return False


# ---------------------------------------------------------------------------
# Application
# ---------------------------------------------------------------------------


class AblageApp(Gtk.Application):
    def __init__(self):
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.HANDLES_COMMAND_LINE)
        self.cfg_path = core.config_path()
        self.cfg: core.Config | None = None
        self.shelf: list[str] = []
        self.saved_shelf: list[str] = []
        self.window: Gtk.Window | None = None
        self.toast: Gtk.Window | None = None
        self.toast_timer = 0
        self.toast_hover = False
        self.close_timer = 0
        self.status_text = "Drop files on a tile"
        self.indicator = None
        self.status_icon = None
        self.monitor: Gio.FileMonitor | None = None
        self.screenshot_dir = ""
        self.pending_shots: dict[str, int] = {}
        self.shot_toggle_items: list[Gtk.CheckMenuItem] = []
        self.kdeconnect = core.kdeconnect_available()
        self.convert_tile: Tile | None = None
        self.release: core.Release | None = None
        self.update_phase = "idle"   # idle / checking / installing / failed
        self.update_msg = ""
        self.update_banner: Gtk.Box | None = None
        self.auto_update_items: list[Gtk.CheckMenuItem] = []

    # -- Lifecycle ----------------------------------------------------------

    def do_startup(self):
        Gtk.Application.do_startup(self)
        # Only theme colours are used, so light/dark switches need no reload.
        provider = Gtk.CssProvider()
        provider.load_from_data(style.CSS)
        Gtk.StyleContext.add_provider_for_screen(
            Gdk.Screen.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        theme = Gtk.IconTheme.get_default()
        for d in ICON_DIRS:
            if d.is_dir():
                theme.append_search_path(str(d))

        defaults = [GLib.get_user_special_dir(x) for x in (
            GLib.UserDirectory.DIRECTORY_DESKTOP,
            GLib.UserDirectory.DIRECTORY_DOCUMENTS,
            GLib.UserDirectory.DIRECTORY_DOWNLOAD)]
        self.cfg = core.load_config(self.cfg_path, [d for d in defaults if d])
        self.shelf = core.load_shelf(core.shelf_path())  # the shelf survives restarts and updates
        self.saved_shelf = list(self.shelf)
        self.cfg.targets = [t for t in self.cfg.targets if t.kind != "app" or app_info_for(t)]

        for name, cb in (("show", lambda *_: self.show_window()),
                         ("toggle", lambda *_: self.toggle_window()),
                         ("quit", lambda *_: self.quit())):
            act = Gio.SimpleAction.new(name, None)
            act.connect("activate", cb)
            self.add_action(act)

        self.hold()  # keep running without an open window (tray app)
        self.setup_tray()
        self.update_screenshot_watch()
        self.drag_opener = DragOpener(self.show_window_near) if DragOpener.supported() else None
        GLib.timeout_add_seconds(5, lambda: (self.check_updates(), False)[1])
        GLib.timeout_add_seconds(6 * 3600, lambda: (self.check_updates(), True)[1])

    def do_command_line(self, cmdline: Gio.ApplicationCommandLine):
        args = cmdline.get_arguments()[1:]
        files = []
        mode = "show"
        for a in args:
            if a in ("--toggle", "-t"):
                mode = "toggle"
            elif a in ("--background", "-b"):
                mode = "background"
            elif a in ("--quit", "-q"):
                mode = "quit"
            elif a == "--install-update":  # check and install right away (for testing)
                mode = "install-update"
            elif a.startswith("-"):
                # printerr_literal only exists since GLib 2.80 – otherwise report locally.
                msg = f"Ablage: unknown option {a} (see ablage --help)\n"
                if hasattr(cmdline, "printerr_literal"):
                    cmdline.printerr_literal(msg)
                else:
                    sys.stderr.write(msg)
                return 2
            else:
                f = cmdline.create_file_for_arg(a)
                if f.get_path() and os.path.exists(f.get_path()):
                    files.append(f.get_path())
        if mode == "quit":
            self.quit()
            return 0
        if mode == "install-update":
            self.force_install = True
            self.check_updates()
            return 0
        if files:
            self.add_to_shelf(files)
            self.show_window()
        elif mode == "toggle":
            self.toggle_window()
        elif mode == "show":
            self.show_window()
        return 0

    def save(self):
        try:
            core.save_config(self.cfg, self.cfg_path)
        except OSError as e:
            self.set_status(f"Settings not saved: {e}")

    # -- Tray ---------------------------------------------------------------

    def tray_menu(self) -> Gtk.Menu:
        menu = Gtk.Menu()
        upd = Gtk.MenuItem(label="Update available …")
        upd.connect("activate", lambda *_: self.install_update())
        upd.set_no_show_all(True)
        menu.append(upd)
        self.tray_update_item = upd
        item = Gtk.MenuItem(label="Open Ablage")
        item.connect("activate", lambda *_: self.show_window())
        menu.append(item)
        self.tray_open_item = item
        menu.append(Gtk.SeparatorMenuItem())
        menu.append(self.make_screenshot_toggle())
        menu.append(Gtk.SeparatorMenuItem())
        for it in self.make_update_items():
            menu.append(it)
        menu.append(Gtk.SeparatorMenuItem())
        q = Gtk.MenuItem(label="Quit Ablage")
        q.connect("activate", lambda *_: self.quit())
        menu.append(q)
        menu.show_all()
        return menu

    def setup_tray(self):
        if AppIndicator is not None:
            ind = AppIndicator.Indicator.new(
                "ablage", "ablage-symbolic", AppIndicator.IndicatorCategory.APPLICATION_STATUS)
            for d in ICON_DIRS:
                if d.is_dir():
                    ind.set_icon_theme_path(str(d))
                    break
            ind.set_title("Ablage")
            ind.set_status(AppIndicator.IndicatorStatus.ACTIVE)
            menu = self.tray_menu()
            ind.set_menu(menu)
            ind.set_secondary_activate_target(self.tray_open_item)  # middle click opens directly
            self.indicator = ind
            self.tray_menu_ref = menu
        else:
            # Fallback (e.g. XFCE/X11 without AppIndicator): classic StatusIcon.
            with _quiet_deprecation():
                si = Gtk.StatusIcon.new_from_icon_name("ablage-symbolic")
                si.set_tooltip_text("Ablage")
                si.set_visible(True)
            menu = self.tray_menu()
            si.connect("activate", lambda *_: self.toggle_window())
            si.connect("popup-menu", lambda icon, button, time: menu.popup(
                None, None, Gtk.StatusIcon.position_menu, icon, button, time))
            self.status_icon = si
            self.tray_menu_ref = menu

    def flash_icon(self):
        if self.indicator is not None:
            self.indicator.set_icon_full("ablage-full-symbolic", "Ablage")
            GLib.timeout_add(1500, lambda: (self.indicator.set_icon_full("ablage-symbolic", "Ablage"), False)[1])

    def make_screenshot_toggle(self) -> Gtk.CheckMenuItem:
        item = Gtk.CheckMenuItem(label="Put Screenshots on Shelf Automatically")
        item.set_active(self.cfg.screenshots_to_shelf)
        item.connect("toggled", self.on_screenshot_toggled)
        self.shot_toggle_items.append(item)
        return item

    def on_screenshot_toggled(self, item):
        val = item.get_active()
        if val == self.cfg.screenshots_to_shelf:
            return
        self.cfg.screenshots_to_shelf = val
        for other in self.shot_toggle_items:
            if other is not item and other.get_active() != val:
                other.set_active(val)
        self.save()
        self.update_screenshot_watch()
        if val:
            self.set_status(f"Watching {self.screenshot_dir}")

    # -- Updates ------------------------------------------------------------

    def make_update_items(self) -> list[Gtk.MenuItem]:
        ver = Gtk.MenuItem(label=f"Ablage {__version__}")
        ver.set_sensitive(False)
        check = Gtk.MenuItem(label="Check for Updates …")
        check.connect("activate", lambda *_: self.check_updates(manual=True))
        auto = Gtk.CheckMenuItem(label="Install Updates Automatically")
        auto.set_active(self.cfg.auto_update)
        auto.connect("toggled", self.on_auto_update_toggled)
        self.auto_update_items.append(auto)
        return [ver, check, auto]

    def on_auto_update_toggled(self, item):
        val = item.get_active()
        if val == self.cfg.auto_update:
            return
        self.cfg.auto_update = val
        for other in self.auto_update_items:
            if other is not item and other.get_active() != val:
                other.set_active(val)
        self.save()
        if val and self.release is not None:
            self.install_update()

    def installed_copy(self) -> bool:
        """Only a copy installed by install.sh updates itself (not a source checkout)."""
        data = os.environ.get("XDG_DATA_HOME") or os.path.join(Path.home(), ".local", "share")
        return HERE.parent.resolve() == (Path(data) / "ablage").resolve()

    def check_updates(self, manual: bool = False):
        if self.update_phase in ("checking", "installing"):
            return

        def done(res):
            self.update_phase = "idle"
            if isinstance(res, Exception) or res is None:
                if manual:
                    self.set_status("Couldn't check for updates" + (f": {res}" if res else ""))
            elif core.is_newer(res.version, __version__):
                self.release = res
                self.refresh_update_banner()
                auto = self.cfg.auto_update and not manual and not self.window_visible()
                if auto or getattr(self, "force_install", False):
                    self.install_update()
            elif manual:
                self.set_status(f"Ablage {__version__} is up to date")
            self.refresh_update_banner()
        self.update_phase = "checking"
        run_in_thread(lambda: core.fetch_latest(__version__), done)

    def install_update(self):
        rel = self.release
        if rel is None or self.update_phase == "installing":
            return
        if not self.installed_copy():
            self.update_failed("Running from a source folder – update it with git pull")
            return
        import tempfile
        tmp = Path(tempfile.mkdtemp(prefix="ablage-update-"))

        def work():
            tarball = core.download(rel.url, tmp / core.UPDATE_ASSET)
            GLib.idle_add(lambda: (self.set_update_phase("installing", f"Installing {rel.version} …"), False)[1])
            src = core.unpack_update(tarball, tmp, rel.version)
            code, out = core.run_installer(src)
            if code != 0:
                raise RuntimeError(out.splitlines()[-1] if out else f"install.sh failed ({code})")
            return True

        def done(res):
            import shutil
            shutil.rmtree(tmp, ignore_errors=True)
            if isinstance(res, Exception):
                self.update_failed(str(res))
            else:
                self.restart()
        self.set_update_phase("installing", f"Downloading {rel.version} …")
        run_in_thread(work, done)

    def restart(self):
        """Start the freshly installed version once this process has quit."""
        import subprocess
        launcher = Path.home() / ".local" / "bin" / "ablage"
        subprocess.Popen(
            ["sh", "-c", 'while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec "$2" --background',
             "sh", str(os.getpid()), str(launcher)],
            start_new_session=True, stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.quit()

    def set_update_phase(self, phase: str, msg: str = ""):
        self.update_phase, self.update_msg = phase, msg
        self.refresh_update_banner()

    def update_failed(self, msg: str):
        self.set_update_phase("failed", msg)

    def open_release_page(self):
        url = self.release.page if self.release else core.RELEASES_PAGE
        Gtk.show_uri_on_window(self.window, url, Gtk.get_current_event_time())

    def build_update_banner(self) -> Gtk.Box:
        box = Gtk.Box(spacing=10)
        box.get_style_context().add_class("ablage-update")
        icon = Gtk.Image.new_from_icon_name("software-update-available-symbolic", Gtk.IconSize.DND)
        box.pack_start(icon, False, False, 0)
        texts = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        self.update_title = Gtk.Label(xalign=0)
        self.update_title.get_style_context().add_class("ablage-update-title")
        self.update_sub = Gtk.Label(xalign=0)
        self.update_sub.set_line_wrap(True)
        self.update_sub.set_max_width_chars(40)
        self.update_sub.get_style_context().add_class("ablage-update-sub")
        texts.pack_start(self.update_title, False, False, 0)
        texts.pack_start(self.update_sub, False, False, 0)
        box.pack_start(texts, True, True, 0)
        self.update_spinner = Gtk.Spinner()
        box.pack_end(self.update_spinner, False, False, 0)
        self.update_btn = Gtk.Button()
        self.update_btn.connect("clicked", self.on_update_clicked)
        self.update_btn.set_valign(Gtk.Align.CENTER)
        box.pack_end(self.update_btn, False, False, 0)
        notes = Gtk.LinkButton.new_with_label(core.RELEASES_PAGE, "What's new")
        notes.connect("activate-link", lambda *_: (self.open_release_page(), True)[1])
        notes.set_valign(Gtk.Align.CENTER)
        self.update_notes = notes
        box.pack_end(notes, False, False, 0)
        box.set_no_show_all(True)
        for w in (icon, texts, self.update_title, self.update_sub, self.update_btn, notes):
            w.show()
        self.update_banner = box
        return box

    def on_update_clicked(self, *_):
        if self.update_phase == "failed":
            self.open_release_page()
        else:
            self.install_update()

    def refresh_update_banner(self):
        rel = self.release
        if getattr(self, "tray_update_item", None) is not None:
            self.tray_update_item.set_visible(rel is not None)
            if rel is not None:
                self.tray_update_item.set_label(f"⬆ Install Ablage {rel.version} …")
        if self.update_banner is None:
            return
        if rel is None:
            self.update_banner.hide()
            return
        self.update_title.set_text(f"Ablage {rel.version} is available")
        ctx = self.update_sub.get_style_context()
        ctx.remove_class("error")
        installing = self.update_phase == "installing"
        if installing:
            self.update_sub.set_text(self.update_msg)
        elif self.update_phase == "failed":
            self.update_sub.set_text(self.update_msg)
            ctx.add_class("error")
        else:
            self.update_sub.set_text(f"You have {__version__}")
        btn_ctx = self.update_btn.get_style_context()
        if self.update_phase == "failed":
            self.update_btn.set_label("Download")
            btn_ctx.remove_class("suggested-action")
        else:
            self.update_btn.set_label("Install & Restart")
            btn_ctx.add_class("suggested-action")
        self.update_btn.set_visible(not installing)
        self.update_notes.set_visible(not installing)
        self.update_spinner.set_visible(installing)
        if installing:
            self.update_spinner.start()
        else:
            self.update_spinner.stop()
        self.update_banner.show()

    # -- Window -------------------------------------------------------------

    def build_window(self):
        win = Gtk.ApplicationWindow(application=self)
        win.set_title("Ablage")
        win.set_icon_name("ablage")
        win.set_resizable(False)
        win.set_keep_above(True)
        win.set_skip_taskbar_hint(True)
        win.set_type_hint(Gdk.WindowTypeHint.UTILITY)
        win.set_position(Gtk.WindowPosition.MOUSE)
        win.connect("delete-event", lambda *_: (self.hide_window(), True)[1])
        win.connect("key-press-event", self.on_key)

        hb = Gtk.HeaderBar()
        hb.set_show_close_button(True)
        title_box = Gtk.Box(spacing=8)
        title_box.pack_start(logo_image(26), False, False, 0)
        title = Gtk.Label(label="Ablage")
        title.get_style_context().add_class("ablage-title")
        title_box.pack_start(title, False, False, 0)
        hb.set_custom_title(title_box)
        add_btn = Gtk.MenuButton()
        add_btn.set_image(Gtk.Image.new_from_icon_name("list-add-symbolic", Gtk.IconSize.BUTTON))
        add_btn.set_tooltip_text("Add tile / settings")
        add_btn.set_popup(self.build_add_menu())
        hb.pack_start(add_btn)
        win.set_titlebar(hb)

        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        outer.set_border_width(14)

        outer.pack_start(self.build_update_banner(), False, False, 0)

        self.status_label = Gtk.Label(label=self.status_text, xalign=0)
        self.status_label.set_ellipsize(Pango.EllipsizeMode.END)
        self.status_label.set_max_width_chars(60)
        self.status_label.get_style_context().add_class("dim-label")
        outer.pack_start(self.status_label, False, False, 0)

        self.grid = Gtk.FlowBox()
        self.grid.set_selection_mode(Gtk.SelectionMode.NONE)
        self.grid.set_min_children_per_line(5)
        self.grid.set_max_children_per_line(5)
        self.grid.set_row_spacing(8)
        self.grid.set_column_spacing(8)
        self.grid.set_homogeneous(True)
        self.grid.set_activate_on_single_click(False)
        outer.pack_start(self.grid, False, False, 0)

        outer.pack_start(Gtk.Separator(), False, False, 0)

        head = Gtk.Box(spacing=6)
        lab = Gtk.Label(label="<b>Shelf</b>", use_markup=True, xalign=0)
        head.pack_start(lab, True, True, 0)
        self.clear_btn = Gtk.Button.new_with_label("Clear")
        self.clear_btn.set_relief(Gtk.ReliefStyle.NONE)
        self.clear_btn.connect("clicked", lambda *_: self.clear_shelf())
        head.pack_end(self.clear_btn, False, False, 0)
        outer.pack_start(head, False, False, 0)

        shelf_frame = Gtk.EventBox()
        self.shelf_box_outer = Gtk.Box()
        self.shelf_box_outer.get_style_context().add_class("ablage-shelf")
        scroller = Gtk.ScrolledWindow()
        scroller.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.NEVER)
        scroller.set_size_request(380, 72)
        self.shelf_box = Gtk.Box(spacing=6)
        scroller.add(self.shelf_box)
        self.shelf_box_outer.pack_start(scroller, True, True, 0)
        shelf_frame.add(self.shelf_box_outer)
        make_drop_target(shelf_frame, lambda paths, _c: self.add_to_shelf(paths),
                         hover_widget=self.shelf_box_outer)
        outer.pack_start(shelf_frame, False, False, 0)

        foot = Gtk.Box(spacing=6)
        version = Gtk.Label(label=f"Ablage {__version__}", xalign=0)
        hint = Gtk.Label(label="Ctrl/Alt copies · drag tiles to sort", xalign=1)
        for lab in (version, hint):
            lab.get_style_context().add_class("ablage-hint")
            lab.get_style_context().add_class("dim-label")
        hint.set_tooltip_text(
            "On X11, dragging a file onto the top bar near the tray icon opens Ablage · "
            "Bind ablage --toggle to a shortcut (e.g. Ctrl+Alt+D) · Hold Ctrl/Alt when dropping on a "
            "folder to copy instead of move · Drag a tile onto another to sort · Right-click a tile to remove it")
        foot.pack_start(version, False, False, 0)
        foot.pack_end(hint, False, False, 0)
        outer.pack_start(foot, False, False, 0)

        win.add(outer)
        self.window = win
        self.rebuild_tiles()
        self.rebuild_shelf()

    def build_add_menu(self) -> Gtk.Menu:
        menu = Gtk.Menu()
        for label, cb in (("Add Folder …", lambda *_: self.add_target("folder")),
                          ("Add App …", lambda *_: self.add_app()),
                          ("Add Script …", lambda *_: self.add_target("script"))):
            item = Gtk.MenuItem(label=label)
            item.connect("activate", cb)
            menu.append(item)
        menu.append(Gtk.SeparatorMenuItem())
        menu.append(self.make_screenshot_toggle())
        item = Gtk.MenuItem(label="Choose Screenshot Folder …")
        item.connect("activate", lambda *_: self.choose_screenshot_dir())
        menu.append(item)
        menu.append(Gtk.SeparatorMenuItem())
        for it in self.make_update_items():
            menu.append(it)
        menu.append(Gtk.SeparatorMenuItem())
        item = Gtk.MenuItem(label="Quit Ablage")
        item.connect("activate", lambda *_: self.quit())
        menu.append(item)
        menu.show_all()
        return menu

    def on_key(self, w, event):
        if event.keyval == Gdk.KEY_Escape:
            self.hide_window()
            return True
        return False

    def show_window(self):
        self.hide_toast()
        if self.window is None:
            self.build_window()
        self.cancel_close()
        self.window.show_all()
        self.clear_btn.set_visible(bool(self.shelf))
        self.refresh_update_banner()
        gdk_win = self.window.get_window()
        if gdk_win is not None and type(gdk_win).__name__ == "X11Window":
            gi.require_version("GdkX11", "3.0")
            from gi.repository import GdkX11
            self.window.present_with_time(GdkX11.x11_get_server_time(gdk_win))
        else:
            self.window.present()

    def show_window_near(self, zone: core.Rect, at_top: bool):
        """Open the window next to the panel bar a file is being dragged onto."""
        if self.window is None:
            self.build_window()
        self.window.get_child().show_all()  # so the size below is the real one
        self.clear_btn.set_visible(bool(self.shelf))
        _min, nat = self.window.get_preferred_size()
        x = zone[0] + zone[2] - nat.width - 8
        y = zone[1] + zone[3] + 8 if at_top else zone[1] - nat.height - 8
        self.window.move(x, y)
        self.show_window()
        self.window.move(x, y)  # some window managers place it again when mapping
        debug("panel shown at", x, y, "visible", self.window.get_visible())

    def hide_window(self):
        self.cancel_close()
        if self.window is not None:
            self.window.hide()

    def toggle_window(self):
        if self.window is not None and self.window.get_visible():
            self.hide_window()
        else:
            self.show_window()

    def window_visible(self) -> bool:
        return self.window is not None and self.window.get_visible()

    def cancel_close(self):
        if self.close_timer:
            GLib.source_remove(self.close_timer)
            self.close_timer = 0

    def set_status(self, msg: str, close: bool = False):
        self.status_text = msg
        if self.window is not None:
            self.status_label.set_text(msg)
            self.status_label.set_tooltip_text(msg)
        if close:
            self.cancel_close()

            def _close():
                self.close_timer = 0
                self.hide_window()
                return False
            self.close_timer = GLib.timeout_add(1200, _close)

    # -- Tiles --------------------------------------------------------------

    def rebuild_tiles(self):
        if self.window is None:
            return
        for c in self.grid.get_children():
            self.grid.remove(c)
        mv = self.move_tile
        tiles: dict[str, Tile] = {}
        if self.kdeconnect:
            tiles["send"] = Tile("Send to", badge="send", icon_name=("kdeconnect", "smartphone", "phone", "send-to"),
                                 on_drop=lambda p, _c: self.send_kdeconnect(p), tooltip="Send to (KDE Connect)",
                                 tile_id="send", on_reorder=mv)
        self.convert_tile = Tile("Convert", badge="convert", icon_name=("view-refresh", "media-playlist-repeat", "system-run"),
                                 on_drop=lambda p, _c: self.show_convert_menu(p),
                                 tooltip="Convert images, video and audio", tile_id="convert", on_reorder=mv)
        tiles["zip"] = Tile("Create Zip", badge="zip", icon_name=("package-x-generic", "application-zip", "archive-manager"),
                            on_drop=lambda p, _c: self.zip(p), tile_id="zip", on_reorder=mv)
        tiles["resize"] = Tile("Shrink Images", badge="resize", icon_name=("image-x-generic", "image"),
                               on_drop=lambda p, _c: self.shrink(p), tile_id="resize", on_reorder=mv)
        tiles["convert"] = self.convert_tile
        tiles["copypath"] = Tile("Copy Path", badge="link", icon_name=("edit-copy", "insert-link"),
                                 on_drop=lambda p, _c: self.copy_paths(p), tile_id="copypath", on_reorder=mv)
        for t in self.cfg.targets:
            tiles[t.id] = self.tile_for_target(t)
        tiles = [tiles[i] for i in core.ordered_tile_ids(list(tiles), self.cfg.tile_order)]
        for tile in tiles:
            child = Gtk.FlowBoxChild()
            child.set_can_focus(False)
            child.add(tile)
            self.grid.add(child)
        self.grid.show_all()

    def move_tile(self, tile_id: str, onto: str):
        ids = [c.get_child().tile_id for c in self.grid.get_children()]
        new = core.move_tile(ids, tile_id, onto)
        if new != ids:
            self.cfg.tile_order = new
            self.save()
            GLib.idle_add(lambda: (self.rebuild_tiles(), False)[1])  # not inside the drop handler

    def tile_for_target(self, t: core.Target) -> Tile:
        remove = lambda: self.remove_target(t.id)  # noqa: E731
        drop = lambda paths, copy: self.drop_on(t, paths, copy)  # noqa: E731
        kw = dict(tile_id=t.id, on_reorder=self.move_tile)
        if t.kind == "app":
            info = app_info_for(t)
            name = info.get_display_name() if info else t.name
            pb = None
            if info and info.get_icon():
                ii = Gtk.IconTheme.get_default().lookup_by_gicon(
                info.get_icon(), style.BADGE_SIZE, Gtk.IconLookupFlags.FORCE_SIZE)
                pb = ii.load_icon() if ii else None
            return Tile(name, pixbuf=pb, icon_name=("application-x-executable",), on_drop=drop, on_remove=remove,
                        tooltip=name, **kw)
        if t.kind == "script":
            return Tile(t.name, badge="script", icon_name=("text-x-script", "utilities-terminal"),
                        on_drop=drop, on_remove=remove, tooltip=t.path, **kw)
        return Tile(t.name, pixbuf=icon_for_path(t.path, style.BADGE_SIZE), on_drop=drop, on_remove=remove,
                    tooltip=t.path, **kw)

    def remove_target(self, tid: str):
        self.cfg.targets = [t for t in self.cfg.targets if t.id != tid]
        self.save()
        self.rebuild_tiles()

    def add_target(self, kind: str):
        folder = kind == "folder"
        dlg = Gtk.FileChooserNative.new(
            "Add Folder" if folder else "Add Script", self.window,
            Gtk.FileChooserAction.SELECT_FOLDER if folder else Gtk.FileChooserAction.OPEN,
            "Add", "Cancel")
        dlg.set_select_multiple(True)
        if dlg.run() == Gtk.ResponseType.ACCEPT:
            known = {t.path for t in self.cfg.targets}
            for f in dlg.get_files():
                p = f.get_path()
                if p and p not in known:
                    self.cfg.targets.append(core.Target(kind, p))
            self.save()
            self.rebuild_tiles()
        dlg.destroy()

    def add_app(self):
        dlg = Gtk.AppChooserDialog.new_for_content_type(self.window, Gtk.DialogFlags.MODAL, "application/octet-stream")
        dlg.set_heading("Add App – dropped files will be opened with it")
        w = dlg.get_widget()
        w.set_show_all(True)
        w.set_show_default(False)
        if dlg.run() == Gtk.ResponseType.OK:
            info = dlg.get_app_info()
            app_id = info.get_id() if info else None
            if not app_id and isinstance(info, Gio.DesktopAppInfo):
                app_id = info.get_filename()
            if app_id and all(t.path != app_id for t in self.cfg.targets):
                self.cfg.targets.append(core.Target("app", app_id))
                self.save()
                self.rebuild_tiles()
        dlg.destroy()

    # -- Actions -----------------------------------------------------------

    def drop_on(self, t: core.Target, paths: list[str], copy: bool):
        if t.kind == "folder":
            self.set_status("Copying …" if copy else "Moving …")

            def done(res):
                if isinstance(res, Exception):
                    self.set_status(f"Error: {res}")
                    return
                if not copy:
                    moved = {str(p) for p in res.moved_sources}
                    if moved & set(self.shelf):
                        self.shelf = [s for s in self.shelf if s not in moved]
                        self.rebuild_shelf()
                msg, ok = core.transfer_message(res, t.name, copy)
                self.set_status(msg, close=ok)
            run_in_thread(lambda: core.transfer(paths, t.path, copy), done)
        elif t.kind == "app":
            info = app_info_for(t)
            if info is None:
                self.set_status(f"{t.name} not found")
                return
            try:
                info.launch([Gio.File.new_for_path(p) for p in paths], None)
                self.set_status(f"Opened {len(paths)} file(s) in {info.get_display_name()}", close=True)
            except GLib.Error as e:
                self.set_status(f"Error: {e.message}")
        elif t.kind == "script":
            self.set_status(f"Running {t.name} …")

            def done(res):
                if isinstance(res, Exception):
                    self.set_status(f"{t.name} failed: {res}")
                    return
                r = core.script_result(*res, t.name)
                if r.clipboard:
                    set_clipboard(r.clipboard)
                self.set_status(r.message, close=r.ok)
            run_in_thread(lambda: core.run_script(t.path, paths), done)

    def zip(self, paths):
        self.set_status("Zipping …")

        def done(res):
            if isinstance(res, Exception):
                self.set_status(f"Zip failed: {res}")
                return
            self.set_status(f"Created {res.name}", close=True)
            show_in_file_manager(str(res))
        run_in_thread(lambda: core.make_zip(paths), done)

    def shrink(self, paths):
        self.set_status("Shrinking …")

        def done(res):
            if isinstance(res, Exception):
                self.set_status(f"Error: {res}")
            elif res:
                self.set_status(f"Shrank {len(res)} image(s)", close=True)
            else:
                self.set_status("No images found")
        run_in_thread(lambda: core.shrink_images(paths), done)

    def copy_paths(self, paths):
        set_clipboard("\n".join(paths))
        self.set_status(f"Copied {len(paths)} path(s)", close=True)

    def show_convert_menu(self, paths):
        files, entries = core.convert_menu(paths, core.ffmpeg_available())
        if not files:
            self.set_status(entries[0].label if entries else "Nothing to convert")
            return
        menu = Gtk.Menu()
        for e in entries:
            if e.label == "-":
                menu.append(Gtk.SeparatorMenuItem())
                continue
            item = Gtk.MenuItem(label=e.label)
            if e.action is None:
                item.set_sensitive(False)
            else:
                item.connect("activate", lambda _i, a=e.action: self.convert(a, files))
            menu.append(item)
        menu.show_all()
        # Anchor to the tile: works on Wayland too, where popups need a parent surface.
        anchor = self.convert_tile if self.convert_tile is not None else self.window
        menu.popup_at_widget(anchor, Gdk.Gravity.SOUTH_WEST, Gdk.Gravity.NORTH_WEST, Gtk.get_current_event())
        self.cancel_close()

    def convert(self, action, files):
        self.set_status("Converting …")

        def done(res):
            if isinstance(res, Exception):
                self.set_status(f"Failed: {res}")
                return
            outs, err = res
            msg, ok = core.convert_message(outs, err)
            self.set_status(msg, close=ok)
            if outs:
                show_in_file_manager(str(outs[-1]))
        run_in_thread(lambda: core.run_convert(action, files), done)

    def send_kdeconnect(self, paths):
        self.set_status("Looking for devices …")

        def got_devices(devices):
            if isinstance(devices, Exception) or not devices:
                self.set_status("No KDE Connect device reachable")
                return
            if len(devices) == 1:
                self._share(devices[0], paths)
                return
            dlg = Gtk.Dialog(title="Send to", transient_for=self.window, modal=True)
            dlg.get_content_area().pack_start(
                Gtk.Label(label=f"Send {len(paths)} file(s) to:", margin=12), False, False, 0)
            for i, dev in enumerate(devices):
                dlg.add_button(dev[1], i)
            dlg.add_button("Cancel", Gtk.ResponseType.CANCEL)
            dlg.show_all()
            resp = dlg.run()
            dlg.destroy()
            if isinstance(resp, int) and 0 <= resp < len(devices):
                self._share(devices[resp], paths)
            else:
                self.set_status("Sending cancelled")
        run_in_thread(core.kdeconnect_devices, got_devices)

    def _share(self, dev, paths):
        self.set_status(f"Sending to {dev[1]} …")

        def done(res):
            if isinstance(res, Exception) or res[0] != 0:
                self.set_status(f"Sending failed: {res if isinstance(res, Exception) else res[1]}")
            else:
                self.set_status(f"Sent {len(paths)} file(s) to {dev[1]}", close=True)
        run_in_thread(lambda: core.kdeconnect_share(dev[0], paths), done)

    # -- Shelf -------------------------------------------------------------

    def add_to_shelf(self, paths):
        for p in paths:
            if p not in self.shelf:
                self.shelf.append(p)
        self.set_status(f"{len(self.shelf)} file(s) on the shelf")
        self.rebuild_shelf()

    def remove_from_shelf(self, path):
        self.shelf = [s for s in self.shelf if s != path]
        self.rebuild_shelf()

    def clear_shelf(self):
        self.shelf = []
        self.rebuild_shelf()

    def rebuild_shelf(self):
        self.shelf = [s for s in self.shelf if os.path.lexists(s)]
        if self.shelf != self.saved_shelf:
            try:
                core.save_shelf(self.shelf, core.shelf_path())
                self.saved_shelf = list(self.shelf)
            except OSError as e:
                self.set_status(f"Shelf not saved: {e}")
        if self.window is None:
            return
        for c in self.shelf_box.get_children():
            self.shelf_box.remove(c)
        if not self.shelf:
            lab = Gtk.Label(label="Park files here – drag them out again later")
            lab.get_style_context().add_class("ablage-hint")
            lab.get_style_context().add_class("dim-label")
            self.shelf_box.pack_start(lab, True, True, 0)
        for p in self.shelf:
            self.shelf_box.pack_start(ShelfItem(p, self.remove_from_shelf), False, False, 0)
        self.shelf_box.show_all()
        self.clear_btn.set_visible(bool(self.shelf))

    # -- Screenshots --------------------------------------------------------

    def choose_screenshot_dir(self):
        dlg = Gtk.FileChooserNative.new("Choose Screenshot Folder", self.window,
                                        Gtk.FileChooserAction.SELECT_FOLDER, "Choose", "Cancel")
        if self.screenshot_dir:
            dlg.set_current_folder(self.screenshot_dir)
        if dlg.run() == Gtk.ResponseType.ACCEPT and dlg.get_filename():
            self.cfg.screenshot_dir = dlg.get_filename()
            self.save()
            self.update_screenshot_watch()
            self.set_status(f"Screenshot folder: {self.cfg.screenshot_dir}")
        dlg.destroy()

    def update_screenshot_watch(self):
        if self.monitor is not None:
            self.monitor.cancel()
            self.monitor = None
        pictures = GLib.get_user_special_dir(GLib.UserDirectory.DIRECTORY_PICTURES) or os.path.expanduser("~/Pictures")
        self.screenshot_dir = core.pick_screenshot_dir(self.cfg.screenshot_dir, pictures)
        if not self.cfg.screenshots_to_shelf:
            return
        try:
            gf = Gio.File.new_for_path(self.screenshot_dir)
            self.monitor = gf.monitor_directory(Gio.FileMonitorFlags.WATCH_MOVES, None)
        except GLib.Error as e:
            self.set_status(f"Screenshot folder not readable: {e.message}")
            return
        self.monitor.connect("changed", self.on_dir_changed)

    def on_dir_changed(self, monitor, f, other, event):
        E = Gio.FileMonitorEvent
        if event in (E.RENAMED, E.MOVED_IN):
            f = other if event == E.RENAMED else f
        elif event not in (E.CREATED, E.CHANGES_DONE_HINT):
            return
        if f is None or not f.get_path():
            return
        path = f.get_path()
        if not core.looks_like_screenshot(self.screenshot_dir, os.path.basename(path)):
            return
        # Tools often write in stages – wait briefly until the file is complete.
        if path in self.pending_shots:
            GLib.source_remove(self.pending_shots[path])
        self.pending_shots[path] = GLib.timeout_add(700, self._screenshot_ready, path)

    def _screenshot_ready(self, path):
        self.pending_shots.pop(path, None)
        try:
            if os.path.getsize(path) == 0:
                return False
        except OSError:
            return False
        if path in self.shelf:
            return False
        self.add_to_shelf([path])
        self.set_status("Screenshot added to the shelf")
        self.flash_icon()
        self.show_toast(path)
        return False

    def show_toast(self, path):
        if self.window_visible():
            return
        if self.toast is not None:
            self.toast.destroy()
        t = Gtk.Window(type=Gtk.WindowType.TOPLEVEL)
        t.set_decorated(False)
        t.set_keep_above(True)
        t.set_skip_taskbar_hint(True)
        t.set_skip_pager_hint(True)
        t.set_accept_focus(False)
        t.set_type_hint(Gdk.WindowTypeHint.NOTIFICATION)
        t.set_resizable(False)
        # Rounded corners + shadow need a compositor and an RGBA visual; otherwise draw solid.
        screen = t.get_screen()
        t.get_style_context().add_class("ablage-toast-window")
        if screen.is_composited() and screen.get_rgba_visual() is not None:
            t.set_visual(screen.get_rgba_visual())
            t.set_app_paintable(True)
        else:
            t.get_style_context().add_class("solid")
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.get_style_context().add_class("ablage-toast")

        ev = Gtk.EventBox()
        pb = thumbnail_for_path(path, 240, 150)
        ev.add(Gtk.Image.new_from_pixbuf(pb) if pb else Gtk.Image())
        ev.set_tooltip_text(path)
        make_drag_source(ev, path, thumbnail_for_path(path, 120, 80))
        ev.connect("button-press-event", lambda w, e: (
            open_path(path) if e.type == Gdk.EventType._2BUTTON_PRESS else None, False)[1])
        box.pack_start(ev, False, False, 0)

        row = Gtk.Box(spacing=6)
        row.pack_start(Gtk.Label(label="<b>On the Shelf</b>", use_markup=True, xalign=0), True, True, 0)
        btn = Gtk.Button.new_with_label("Open")
        btn.set_relief(Gtk.ReliefStyle.NONE)
        btn.connect("clicked", lambda *_: (self.hide_toast(), self.show_window()))
        row.pack_end(btn, False, False, 0)
        box.pack_start(row, False, False, 0)
        hint = Gtk.Label(label="Drag out to use · Double-click to open", xalign=0)
        hint.get_style_context().add_class("ablage-hint")
        hint.get_style_context().add_class("dim-label")
        box.pack_start(hint, False, False, 0)

        outer = Gtk.EventBox()
        outer.add(box)
        outer.connect("enter-notify-event", lambda *_: setattr(self, "toast_hover", True))
        outer.connect("leave-notify-event", lambda w, e: setattr(
            self, "toast_hover", e.detail == Gdk.NotifyType.INFERIOR))
        t.add(outer)
        t.show_all()
        # Top right (X11). On Wayland the compositor decides the position.
        mon = Gdk.Display.get_default().get_primary_monitor() or Gdk.Display.get_default().get_monitor(0)
        if mon:
            geo = mon.get_workarea()
            w, _h = t.get_size()
            t.move(geo.x + geo.width - w - 16, geo.y + 16)
        self.toast = t
        self.toast_hover = False
        self.schedule_toast_hide()

    def schedule_toast_hide(self):
        if self.toast_timer:
            GLib.source_remove(self.toast_timer)

        def tick():
            self.toast_timer = 0
            if self.toast_hover:  # pointer over it → keep it
                self.schedule_toast_hide()
            else:
                self.hide_toast()
            return False
        self.toast_timer = GLib.timeout_add_seconds(5, tick)

    def hide_toast(self):
        if self.toast_timer:
            GLib.source_remove(self.toast_timer)
            self.toast_timer = 0
        if self.toast is not None:
            self.toast.destroy()
            self.toast = None


def debug(*args):
    if os.environ.get("ABLAGE_DEBUG"):
        print("[ablage]", *args, file=sys.stderr, flush=True)


class _XdndWatch:
    """X11: notices the moment any app starts a drag and drop.

    Every XDND drag starts with the source taking ownership of the
    ``XdndSelection``; XFixes reports each of these ownership changes.
    """

    def __init__(self):
        import ctypes
        import ctypes.util
        x11 = ctypes.util.find_library("X11")
        xfixes = ctypes.util.find_library("Xfixes")
        if not x11 or not xfixes:
            raise OSError("libX11/libXfixes not found")
        self.x = x = ctypes.CDLL(x11)
        xf = ctypes.CDLL(xfixes)
        vp, ul = ctypes.c_void_p, ctypes.c_ulong
        x.XOpenDisplay.restype, x.XOpenDisplay.argtypes = vp, [ctypes.c_char_p]
        x.XInternAtom.restype, x.XInternAtom.argtypes = ul, [vp, ctypes.c_char_p, ctypes.c_int]
        x.XDefaultRootWindow.restype, x.XDefaultRootWindow.argtypes = ul, [vp]
        x.XPending.restype, x.XPending.argtypes = ctypes.c_int, [vp]
        x.XNextEvent.argtypes = [vp, vp]
        x.XFlush.argtypes = [vp]
        xf.XFixesQueryExtension.argtypes = [vp, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int)]
        xf.XFixesSelectSelectionInput.argtypes = [vp, ul, ul, ul]
        self.dpy = x.XOpenDisplay(None)
        if not self.dpy:
            raise OSError("cannot open X display")
        ev, err = ctypes.c_int(), ctypes.c_int()
        if not xf.XFixesQueryExtension(self.dpy, ctypes.byref(ev), ctypes.byref(err)):
            raise OSError("XFixes missing")
        self.notify_type = ev.value  # XFixesSelectionNotify = event base + 0
        atom = x.XInternAtom(self.dpy, b"XdndSelection", 0)
        xf.XFixesSelectSelectionInput(self.dpy, x.XDefaultRootWindow(self.dpy), atom, 1)  # SetSelectionOwner
        x.XFlush(self.dpy)
        self.buf = ctypes.create_string_buffer(256)  # bigger than any XEvent
        self.ctypes = ctypes

    def drag_started(self) -> bool:
        """Did a drag start since the last call?"""
        started = False
        while self.x.XPending(self.dpy) > 0:
            self.x.XNextEvent(self.dpy, self.buf)
            if self.ctypes.c_int.from_buffer(self.buf).value == self.notify_type:
                started = True
        return started


class DragOpener:
    """X11: open the panel when a file is dragged onto the panel bar holding the tray.

    Tray icons on Linux can't take drops. So while a drag is in progress, reaching
    the right half of the panel bar (where the tray icon lives) opens the panel,
    like dragging onto the menu bar icon on macOS. Wayland doesn't let apps see
    the pointer outside their windows, so there it's the shortcut or a click.
    """

    def __init__(self, on_enter):
        self.on_enter = on_enter
        self.watch = _XdndWatch()
        self.held_since = 0
        self.drag_at = 0
        self.fired = False
        GLib.timeout_add(80, self.poll)

    @staticmethod
    def supported() -> bool:
        if type(Gdk.Display.get_default()).__name__ != "X11Display":
            return False
        try:
            _XdndWatch()
        except OSError as e:
            debug("drag opener off:", e)
            return False
        return True

    def poll(self) -> bool:
        now = GLib.get_monotonic_time()
        if self.watch.drag_started():
            self.drag_at = now
            debug("drag started")
        display = Gdk.Display.get_default()
        _, x, y, mask = Gdk.get_default_root_window().get_device_position(
            display.get_default_seat().get_pointer())
        if not mask & Gdk.ModifierType.BUTTON1_MASK:
            self.held_since = 0
            return True
        if not self.held_since:
            self.held_since, self.fired = now, False
        # Only drags that started while this button press is held (not text selection,
        # moving windows …). The selection is taken a moment after the press.
        if self.fired or self.drag_at < self.held_since - 300_000:
            return True
        mon = display.get_monitor_at_point(x, y)
        g, w = mon.get_geometry(), mon.get_workarea()
        zone = core.tray_zone((g.x, g.y, g.width, g.height), (w.x, w.y, w.width, w.height))
        if core.in_rect(zone, x, y):
            debug("drag reached the panel bar at", x, y)
            self.fired = True
            self.on_enter(zone, zone[1] == g.y)
        return True


class _quiet_deprecation:
    def __enter__(self):
        import warnings
        self._cm = warnings.catch_warnings()
        self._cm.__enter__()
        warnings.simplefilter("ignore", DeprecationWarning)

    def __exit__(self, *exc):
        return self._cm.__exit__(*exc)


USAGE = """Ablage – drop files on tiles

  ablage              show the window (starts Ablage if needed)
  ablage --toggle     show/hide the window (for keyboard shortcuts)
  ablage --background start with the tray icon only (autostart)
  ablage --quit       quit
  ablage FILE …       put files on the shelf
"""


def main(argv=None) -> int:
    argv = list(argv if argv is not None else sys.argv)
    if any(a in ("-h", "--help") for a in argv[1:]):
        print(USAGE, end="")
        return 0
    GLib.set_prgname("ablage")
    GLib.set_application_name("Ablage")
    return AblageApp().run(argv)
