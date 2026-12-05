"""Tests for badge drawing and the CSS (no GTK needed; badge tests need pycairo)."""

import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ablage import style  # noqa: E402

try:
    import cairo
except ImportError:  # pragma: no cover
    cairo = None


class PaletteTests(unittest.TestCase):
    def test_every_tint_has_a_glyph(self):
        self.assertEqual(set(style.TINTS), set(style.GLYPHS))

    def test_gnome_palette_colours(self):
        gnome = {"#3584e4", "#e66100", "#e01b24", "#77767b", "#26a269", "#9141ac"}
        self.assertEqual(set(style.TINTS.values()), gnome)
        self.assertEqual(style.hex_rgb("#FF8000"), (1.0, 128 / 255, 0.0))


class CssTests(unittest.TestCase):
    css = style.CSS.decode()

    def test_balanced_and_classes_present(self):
        self.assertEqual(self.css.count("{"), self.css.count("}"))
        for sel in (".ablage-tile", ".ablage-tile.hover", ".ablage-shelf", ".ablage-shelf.hover",
                    ".ablage-toast", ".ablage-title", "window.ablage-toast-window"):
            self.assertIn(sel, self.css)
        self.assertIn("dashed", self.css)

    def test_flat_theme_colours_only(self):
        # No gradients, no hard-coded light/brand colours, no glossy leftovers.
        self.assertNotIn("gradient", self.css)
        self.assertNotIn("transition", self.css)
        self.assertNotIn("alpha(white", self.css)
        self.assertEqual(re.findall(r"#[0-9a-fA-F]{3,6}\b", self.css), [])

    def test_only_gtk3_colour_names(self):
        # libadwaita-only names (@card_bg_color, @accent_bg_color, @view_bg_color …)
        # break GTK 3 themes, so every @name must be defined here or a GTK 3 theme colour.
        defined = set(re.findall(r"@define-color (\w+)", self.css))
        gtk3 = {"theme_base_color", "theme_bg_color", "theme_fg_color", "theme_selected_bg_color"}
        used = set(re.findall(r"@(\w+)", self.css)) - {"define"}
        self.assertEqual(used - defined - gtk3, set())


@unittest.skipIf(cairo is None, "pycairo not installed")
class BadgeTests(unittest.TestCase):
    def px(self, surf, x, y):
        """(r, g, b, a) at logical (x, y); ARGB32 is premultiplied BGRA in memory."""
        s = int(surf.get_device_scale()[0])
        data, stride = surf.get_data(), surf.get_stride()
        i = int(y * s) * stride + int(x * s) * 4
        b, g, r, a = data[i:i + 4]
        return r, g, b, a

    def test_all_badges_render_flat(self):
        n = style.BADGE_SIZE
        for kind, tint in style.TINTS.items():
            surf = style.render_badge(kind, scale=2)
            self.assertEqual((surf.get_width(), surf.get_height()), (n * 2, n * 2))
            self.assertEqual(surf.get_device_scale(), (2.0, 2.0))
            self.assertEqual(self.px(surf, 0, 0)[3], 0, kind)  # rounded corner is transparent
            expected = tuple(round(c * 255) for c in style.hex_rgb(tint)) + (255,)
            # Solid colour: same value near the top and near the bottom edge (no gradient).
            self.assertEqual(self.px(surf, 4, n / 2), expected, kind)
            self.assertEqual(self.px(surf, n / 2, 2), expected, kind)
            self.assertEqual(self.px(surf, n / 2, n - 2), expected, kind)

    def test_white_glyph_in_centre_area(self):
        surf = style.render_badge("script", scale=2)
        c = style.BADGE_SIZE / 2
        whites = [(x, y) for y in range(-10, 11) for x in range(-10, 11)
                  if min(self.px(surf, c + x, c + y)[:3]) > 240]
        self.assertGreater(len(whites), 15)


if __name__ == "__main__":
    unittest.main()
