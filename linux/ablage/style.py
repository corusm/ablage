"""Ablage – visual style: flat action badges (Cairo) and the GTK CSS.

Follows the GNOME HIG / Adwaita look: flat cards in theme colours, solid
coloured badges with white symbolic glyphs, no gloss or glow. All neutral
colours come from the GTK theme, so light and dark themes both work.

Kept free of GTK so it can be rendered and tested anywhere pycairo runs. The
glyphs are our own vector shapes, so they look the same with every icon theme.
"""

from __future__ import annotations

import math

# Badge colours from the GNOME palette (tile kind → hex). Where the lighter
# shade is too faint behind a white glyph, the next darker shade is used.
TINTS = {
    "send": "#3584e4",      # blue_3     – Send to (KDE Connect)
    "zip": "#e66100",       # orange_4   – Create Zip
    "resize": "#e01b24",    # red_3      – Shrink Images
    "link": "#77767b",      # dark_1     – Copy Path
    "convert": "#26a269",   # green_5    – Convert
    "script": "#9141ac",    # purple_3   – Scripts
}

BADGE_SIZE = 40          # logical px of the rounded square
BADGE_RADIUS = 10        # px – close to the card radius


def hex_rgb(h: str) -> tuple[float, float, float]:
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))  # type: ignore[return-value]


def _rounded_rect(cr, x, y, w, h, r):
    r = min(r, w / 2, h / 2)
    cr.new_sub_path()
    cr.arc(x + w - r, y + r, r, -math.pi / 2, 0)
    cr.arc(x + w - r, y + h - r, r, 0, math.pi / 2)
    cr.arc(x + r, y + h - r, r, math.pi / 2, math.pi)
    cr.arc(x + r, y + r, r, math.pi, 3 * math.pi / 2)
    cr.close_path()


# --- Glyphs on a 24×24 grid, drawn as strokes -------------------------------


def _arrow_head(cr, x, y, angle, size=3.2):
    for side in (-1, 1):
        a = angle + math.pi + side * math.radians(40)
        cr.move_to(x, y)
        cr.line_to(x + size * math.cos(a), y + size * math.sin(a))


def _glyph_send(cr):
    # paper plane
    cr.move_to(3, 11.2)
    cr.line_to(20.5, 3.5)
    cr.line_to(13.2, 20.8)
    cr.line_to(10.8, 13.2)
    cr.close_path()
    cr.move_to(10.8, 13.2)
    cr.line_to(20.5, 3.5)


def _glyph_zip(cr):
    # archive box: lid, body, handle slot
    _rounded_rect(cr, 3, 4, 18, 5, 1.5)
    _rounded_rect(cr, 4.5, 9, 15, 11, 1.5)
    cr.move_to(10, 13)
    cr.line_to(14, 13)


def _glyph_resize(cr):
    # two arrows pointing inwards (shrink)
    cr.move_to(4, 4)
    cr.line_to(10, 10)
    cr.move_to(10, 5)
    cr.line_to(10, 10)
    cr.line_to(5, 10)
    cr.move_to(20, 20)
    cr.line_to(14, 14)
    cr.move_to(14, 19)
    cr.line_to(14, 14)
    cr.line_to(19, 14)


def _glyph_link(cr):
    # two chain links at 45°
    cr.save()
    cr.translate(12, 12)
    cr.rotate(-math.pi / 4)
    _rounded_rect(cr, -10, -3.6, 11, 7.2, 3.6)
    _rounded_rect(cr, -1, -3.6, 11, 7.2, 3.6)
    cr.restore()


def _glyph_convert(cr):
    # two circular arrows
    r = 7.2
    for start, end in ((200, 340), (20, 160)):
        a0, a1 = math.radians(start), math.radians(end)
        cr.new_sub_path()
        cr.arc(12, 12, r, a0, a1)
        x, y = 12 + r * math.cos(a1), 12 + r * math.sin(a1)
        _arrow_head(cr, x, y, a1 + math.pi / 2)


def _glyph_script(cr):
    # terminal window with prompt
    _rounded_rect(cr, 3, 4.5, 18, 15, 2.5)
    cr.move_to(7, 9.5)
    cr.line_to(10, 12)
    cr.line_to(7, 14.5)
    cr.move_to(12, 14.5)
    cr.line_to(16.5, 14.5)


GLYPHS = {
    "send": _glyph_send,
    "zip": _glyph_zip,
    "resize": _glyph_resize,
    "link": _glyph_link,
    "convert": _glyph_convert,
    "script": _glyph_script,
}


def render_badge(kind: str, size: int = BADGE_SIZE, scale: int = 2):
    """Render a flat badge as a ``cairo.ImageSurface`` (device scale = ``scale``):
    a solid rounded square in the tint with a white symbolic glyph."""
    import cairo

    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, size * scale, size * scale)
    surf.set_device_scale(scale, scale)
    cr = cairo.Context(surf)

    _rounded_rect(cr, 0, 0, size, size, BADGE_RADIUS * size / BADGE_SIZE)
    cr.set_source_rgb(*hex_rgb(TINTS[kind]))
    cr.fill()

    gscale = size * 0.5 / 24
    offset = (size - 24 * gscale) / 2
    cr.translate(offset, offset)
    cr.scale(gscale, gscale)
    GLYPHS[kind](cr)
    cr.set_line_width(2.2)
    cr.set_line_cap(cairo.LINE_CAP_ROUND)
    cr.set_line_join(cairo.LINE_JOIN_ROUND)
    cr.set_source_rgb(1, 1, 1)
    cr.stroke()

    surf.flush()
    return surf


# --- GTK CSS ------------------------------------------------------------------

# GTK 3 themes don't define libadwaita's @card_bg_color / @accent_bg_color, so we
# map them onto the classic GTK 3 theme colours every theme provides.
CSS = b"""
@define-color ablage_card_bg @theme_base_color;
@define-color ablage_accent @theme_selected_bg_color;

.ablage-title { font-weight: bold; }
.ablage-hint { font-size: 0.8em; }

/* action / folder tiles: flat cards */
.ablage-tile {
  background-color: @ablage_card_bg;
  border: 1px solid alpha(@theme_fg_color, 0.12);
  border-radius: 12px;
  padding: 8px 4px;
}
.ablage-tile.hover {
  background-color: mix(@ablage_card_bg, @ablage_accent, 0.12);
  border-color: @ablage_accent;
  box-shadow: inset 0 0 0 1px @ablage_accent;
}
.ablage-tile label { font-size: 0.85em; }

/* shelf: plain dashed drop area */
.ablage-shelf {
  border: 1px dashed alpha(@theme_fg_color, 0.3);
  border-radius: 12px;
  padding: 6px;
}
.ablage-shelf.hover {
  border-color: @ablage_accent;
  background-color: alpha(@ablage_accent, 0.08);
}
.ablage-shelf-item label { font-size: 0.75em; }

/* "update available" banner: tinted with the accent colour so it stands out */
.ablage-update {
  background-color: alpha(@ablage_accent, 0.14);
  border: 1px solid alpha(@ablage_accent, 0.6);
  border-radius: 12px;
  padding: 10px;
}
.ablage-update .ablage-update-title { font-weight: bold; }
.ablage-update .ablage-update-sub { font-size: 0.85em; }  /* failures use the theme's own .error colour */

/* screenshot toast: plain popover-like surface */
window.ablage-toast-window { background-color: transparent; }
window.ablage-toast-window.solid { background-color: @theme_bg_color; }
.ablage-toast {
  background-color: @theme_bg_color;
  border: 1px solid alpha(@theme_fg_color, 0.15);
  border-radius: 12px;
  padding: 12px;
  margin: 8px;
}
window.ablage-toast-window:not(.solid) .ablage-toast {
  box-shadow: 0 2px 6px alpha(black, 0.2);
}
window.ablage-toast-window.solid .ablage-toast { margin: 0; border-radius: 0; border: none; }
"""
